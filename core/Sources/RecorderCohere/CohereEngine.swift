import Foundation
import RecorderCore

public enum CohereMLX {
    /// Each model installs under `base/Cohere/<name>/` with its own `installed.json`. Whisper's marker at
    /// `base/installed.json` is never touched. `slot` is the app's one `ModelSlot`, shared with every other engine.
    public static func nano(base: URL, slot: ModelSlot) -> CohereEngine { CohereEngine(spec: .nano, base: base, slot: slot) }
    public static func twoB(base: URL, slot: ModelSlot) -> CohereEngine { CohereEngine(spec: .twoB, base: base, slot: slot) }
}

/// Pinned source of one model and where it installs.
struct CohereSpec: Sendable, Equatable {
    /// Hugging Face repository of Cohere's original weights.
    let repository: String
    /// Full commit hash every file is fetched at.
    let revision: String
    /// Folder under `base/Cohere/`.
    let folder: String
    /// Cohere's bf16 checkpoint. Kept only until the model is installed.
    let weights: CohereFile
    /// Everything else the model reads, kept as downloaded.
    let files: [CohereFile]
    /// What the installed folder takes, converted weights included. Only an estimate: the conversion's output has no pinned size.
    let diskBytes: Int64

    var size: ModelSize {
        ModelSize(downloadBytes: files.reduce(weights.size) { $0 + $1.size }, diskBytes: diskBytes)
    }

    /// The model's folder under `base`. Only this model's files are in it.
    var path: [String] { ["Cohere", folder] }

    // The small files' checksums were taken from copies whose git blob ids match the pinned revision's tree. The 2B
    // repository's processor_config.json and tokenizer.json are byte-identical to Nano's.
    static let nano = CohereSpec(
        repository: "CohereLabs/cohere-transcribe-2.0-nano", revision: "5c711e69110b7a9759876fe2e1ad4d831ab7bdc8", folder: "nano",
        weights: .init(name: "model.safetensors", size: 912_147_414,
                       sha256: "4b59b6cec716eb988ac7e2e519293d42c5ddd6c615f58914849508f6d2bedc14"),
        files: [.init(name: "config.json", size: 1_936,
                      sha256: "257e3681520efc671c34dc065cb04efdb93cb0688ace7654ea2662e5ee506d95"),
                .processorConfig, .tokenizer],
        diskBytes: 490_000_000)
    static let twoB = CohereSpec(
        repository: "CohereLabs/cohere-transcribe-2.0", revision: "48365bd792a8542f8a833ee468c261106a9dc80d", folder: "2b",
        weights: .init(name: "model.safetensors", size: 4_294_823_566,
                       sha256: "fa297096a0ca09110b7d21c89a8987ed5e8bfbd377809221dd45f0da11319e30"),
        files: [.init(name: "config.json", size: 1_938,
                      sha256: "ef82fbeab78cb16d616784ca68a0b718c1fefde75bb22de1703fb7a9fa006a68"),
                .processorConfig, .tokenizer],
        diskBytes: 2_280_000_000)

    /// Files an installed model's folder holds, besides the marker.
    static let installedFiles = ["model.safetensors", "config.json", "tokenizer.json", "processor_config.json"]
    /// The converted weights. The name is the one `installedFiles` lists.
    static let convertedWeights = "model.safetensors"
    /// Where the downloaded checkpoint waits for conversion. MLX reads only `.safetensors` names.
    static let originalWeights = "model.bf16.safetensors"

    func url(of file: CohereFile) -> URL {
        URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file.name)")!
    }

    /// Source, revision, how the weights were quantized at install, and the transcript mode.
    func identity(language: String, chunking: String) -> TranscriberIdentity {
        TranscriberIdentity(engine: "mlx-swift", engineVersion: "0.33.0",
                            model: "\(repository)@\(revision.prefix(7)) q8g64 clean", language: language, chunking: chunking)
    }
}

/// `installed.json`, written after every other file of the model.
struct CohereInstalled: Codable, Equatable {
    static let file = "installed.json"
    /// The layout of the converted weights this build reads. A marker of another format is not installed.
    static let currentFormat = 1
    var repository: String
    var revision: String
    var format: Int
    /// Bytes of each of `CohereSpec.installedFiles`. Only the download was checked by sha256, so this is what tells
    /// converted weights cut short later from whole ones.
    var sizes: [String: Int64]
    var installedAt: Date

    init(spec: CohereSpec, sizes: [String: Int64], installedAt: Date) {
        repository = spec.repository; revision = spec.revision; format = Self.currentFormat
        self.sizes = sizes; self.installedAt = installedAt
    }
}

/// Loaded weights. MLX stays behind this boundary, which also lets the lifecycle be tested without Metal.
protocol CohereSession: Sendable {
    /// At most `CohereWindows.maxSamples` of 16 kHz mono. One segment for the whole input with times relative to its
    /// first sample, or none when the model heard no words.
    func transcribe(_ samples: [Float], language: String) async throws -> [EngineSegmentDTO]
    func unload() async
}

/// One Cohere Transcribe 2 model. Same lifecycle as WhisperKitEngine: one load per session inside the slot, unloaded
/// before returning, also on throw and cancel.
public actor CohereEngine: TranscriptionEngine {
    private let spec: CohereSpec
    private let base: URL
    private let folder: URL
    nonisolated let slot: ModelSlot
    /// (model folder, `Memory.cacheLimit` for the role).
    private let loader: @Sendable (URL, Int) async throws -> any CohereSession
    private let audio: @Sendable (URL) throws -> any MonoAudioSource
    /// (source, destination, bytes received so far): writes the whole file at `destination`.
    private let download: @Sendable (URL, URL, @escaping @Sendable (Int64) -> Void) async throws -> Void
    /// (Cohere's checkpoint, destination): writes the converted weights.
    private let convert: @Sendable (URL, URL) async throws -> Void
    private var transcribing = false
    private var installation: Task<Void, any Error>?

    init(spec: CohereSpec, base: URL, slot: ModelSlot,
         loader: @escaping @Sendable (URL, Int) async throws -> any CohereSession = { try CohereMLXSession(folder: $0, cacheLimit: $1) },
         audio: @escaping @Sendable (URL) throws -> any MonoAudioSource = { try MonoAudioFile(url: $0) },
         download: @escaping @Sendable (URL, URL, @escaping @Sendable (Int64) -> Void) async throws -> Void = {
             try await CohereDownload.fetch($0, to: $1, received: $2)
         },
         convert: @escaping @Sendable (URL, URL) async throws -> Void = { try CohereConversion.convert($0, to: $1) }) {
        self.spec = spec; self.slot = slot; self.loader = loader; self.audio = audio
        self.download = download; self.convert = convert
        self.base = base
        folder = spec.path.reduce(base) { $0.appendingPathComponent($1) }
    }

    public nonisolated var size: ModelSize { spec.size }
    public nonisolated var cutsAtVoices: Bool { true }

    public nonisolated func identity(for request: TranscribeRequest) -> TranscriberIdentity {
        let cuts = request.audio.remote != nil && !VoiceCuts(request.remoteTurns).ranges.isEmpty
        return spec.identity(language: request.language, chunking: cuts ? "voice-quiet-35s" : CohereWindows.chunking)
    }

    public nonisolated func identity(language: String) -> TranscriberIdentity {
        spec.identity(language: language, chunking: CohereWindows.chunking)
    }

    /// Uses the model this engine installed and shares its `ModelSlot`.
    public nonisolated func liveTranscriber() -> any LiveTranscriber {
        CohereLiveTranscriber(slot: slot, spec: spec, loader: loader, folder: {
            guard let folder = await self.installedFolder() else { throw TranscriberError.modelNotInstalled }
            return folder
        })
    }

    /// Remote then self, each track's windows in order. Segment times are in the track file's own time.
    public func transcribe(_ request: TranscribeRequest,
                           progress: @escaping @Sendable (Track, Double) -> Void) async throws -> PerTrack<[EngineSegmentDTO]> {
        guard !transcribing else { throw TranscriberError.engine("Transcription already active") }
        transcribing = true
        defer { transcribing = false }
        var session: (any CohereSession)?
        var holding = false
        do {
            try Task.checkCancellation()
            guard installedFolder() != nil else { throw TranscriberError.modelNotInstalled }
            try await slot.acquire()
            holding = true
            try Task.checkCancellation()
            // Checked again: the model can be removed while this waits for the slot.
            guard let folder = installedFolder() else { throw TranscriberError.modelNotInstalled }
            let loaded = try await loader(folder, CohereMLXSession.cacheLimit)
            session = loaded
            var out = PerTrack<[EngineSegmentDTO]>()
            for track in [Track.remote, .me] {
                guard let url = request.audio[track] else { continue }
                out[track] = try await transcribe(url, track: track, with: loaded, language: request.language,
                                                  cuts: VoiceCuts(track == .remote ? request.remoteTurns : []),
                                                  progress: progress)
            }
            session = nil
            await loaded.unload()
            holding = false
            await slot.release()
            try Task.checkCancellation()
            return out
        } catch {
            await session?.unload()
            if holding { await slot.release() }
            throw (error is CancellationError || Task.isCancelled) ? TranscriberError.cancelled : error
        }
    }

    private func transcribe(_ url: URL, track: Track, with session: any CohereSession, language: String,
                            cuts: VoiceCuts,
                            progress: @escaping @Sendable (Track, Double) -> Void) async throws -> [EngineSegmentDTO] {
        let source = try audio(url)
        let total = Double(max(1, source.estimatedSamples))
        var windows = CohereWindows(cuts: cuts)
        var segments: [EngineSegmentDTO] = []
        progress(track, 0)
        while let window = try windows.next(from: source) {
            try Task.checkCancellation()
            if !window.isSilent {
                let silence = [Float](repeating: 0, count: windows.padding)
                let input = silence + window.samples + silence
                segments += window.placed(try await session.transcribe(input, language: language), padding: windows.padding)
            }
            progress(track, min(1.0.nextDown, Double(window.end) / total))
        }
        try Task.checkCancellation()
        progress(track, 1)
        return segments
    }

    // MARK: ModelProvider

    public func status() async -> ModelStatus { installedFolder() != nil ? .ready : .notInstalled }

    /// Downloads the pinned files, checks each against its sha256, converts the weights inside the slot and writes the
    /// marker last. A second call while one runs waits for the first. Downloads stay for a retry, checked or not.
    public func install(progress: @escaping @Sendable (ModelStatus) -> Void) async throws {
        if let installation { try await installation.value; return }
        if installedFolder() != nil {
            // Reached through a link, the folder can be another install's, as for a removal.
            if (try? ModelFolder.existing(spec.path, in: base)) != nil { removeOriginal() }
            progress(.ready); return
        }
        let task = Task { try await performInstall(progress: progress) }
        installation = task
        do {
            try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            installation = nil
        } catch { installation = nil; throw error }
    }

    /// The model's folder holds only this model's files, so it goes whole. A folder reached through a link is refused
    /// before anything goes. The marker goes first: a removal cut short reads as not installed, not as an install with
    /// files missing.
    public func remove(check: @Sendable () async throws -> Void) async throws {
        guard installation == nil, !transcribing else { throw TranscriberError.modelInUse }
        try await slot.acquire()
        do {
            try await check()
            // Checked again: an install or a transcription can start while this waits. Nothing below suspends.
            guard installation == nil, !transcribing else { throw TranscriberError.modelInUse }
            try removeFolder()
        } catch { await slot.release(); throw error }
        await slot.release()
    }

    public func hasFiles() -> Bool { ModelFolder.holdsFiles(spec.path, in: base) }

    private func removeFolder() throws {
        guard let folder = try ModelFolder.existing(spec.path, in: base) else { return }
        let manager = FileManager.default
        let marker = folder.appendingPathComponent(CohereInstalled.file)
        if manager.fileExists(atPath: marker.path) { try manager.removeItem(at: marker) }
        try manager.removeItem(at: folder)
    }

    private func performInstall(progress: @escaping @Sendable (ModelStatus) -> Void) async throws {
        // Before anything is written or deleted: through a link, an install would repair or delete what it points at.
        _ = try ModelFolder.existing(spec.path, in: base)
        let manager = FileManager.default
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let marker = folder.appendingPathComponent(CohereInstalled.file)
        if manager.fileExists(atPath: marker.path) { try manager.removeItem(at: marker) }

        progress(.downloading(fraction: 0))
        let downloads = spec.files.map { ($0, $0.name) } + [(spec.weights, CohereSpec.originalWeights)]
        let total = Double(downloads.reduce(0) { $0 + $1.0.size })
        var done: Int64 = 0
        for (file, name) in downloads {
            try Task.checkCancellation()
            let local = folder.appendingPathComponent(name)
            if try !file.matches(local) {
                try? manager.removeItem(at: local)
                let partial = folder.appendingPathComponent(name + ".download")
                // A finished download whose check was cancelled is still whole.
                if try !file.matches(partial) {
                    try? manager.removeItem(at: partial)
                    try await download(spec.url(of: file), partial) { [done] received in
                        progress(.downloading(fraction: min(1, Double(done + min(received, file.size)) / total)))
                    }
                    try Task.checkCancellation()
                    guard try file.matches(partial) else {
                        try? manager.removeItem(at: partial)
                        throw TranscriberError.engine("\(file.name) from \(spec.repository) does not match its pinned sha256")
                    }
                }
                try manager.moveItem(at: partial, to: local)
            }
            done += file.size
            progress(.downloading(fraction: Double(done) / total))
        }

        progress(.optimizing)
        try Task.checkCancellation()
        let original = folder.appendingPathComponent(CohereSpec.originalWeights)
        let converted = folder.appendingPathComponent(CohereSpec.convertedWeights)
        let partial = folder.appendingPathComponent("model.partial.safetensors")
        try await slot.acquire()
        do {
            try? manager.removeItem(at: partial)
            try await convert(original, partial)
            try Task.checkCancellation()
            if manager.fileExists(atPath: converted.path) { try manager.removeItem(at: converted) }
            try manager.moveItem(at: partial, to: converted)
        } catch {
            try? manager.removeItem(at: partial)
            await slot.release()
            throw error
        }
        await slot.release()

        try Task.checkCancellation()
        // A marker over a file that is gone, changed or empty would read as not installed, after the checkpoint is gone.
        var sizes: [String: Int64] = [:]
        for name in CohereSpec.installedFiles {
            guard let size = wholeSize(of: name) else {
                throw TranscriberError.engine("\(name) of \(spec.repository) is missing, empty or changed after its check")
            }
            sizes[name] = size
        }
        let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(CohereInstalled(spec: spec, sizes: sizes, installedAt: Date())).write(to: marker, options: .atomic)
        // Only now: until the marker is written, a retry converts the checked checkpoint again instead of fetching it.
        removeOriginal()
        progress(.ready)
    }

    /// Cohere's checkpoint, once the model is installed. One left by a quit or a failed removal goes when the installed
    /// model is installed again.
    private func removeOriginal() {
        try? FileManager.default.removeItem(at: folder.appendingPathComponent(CohereSpec.originalWeights))
    }

    /// The model's folder, when its marker names this spec and this build's weight format and every file is whole at the
    /// size the marker records.
    func installedFolder() -> URL? {
        let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
        guard let data = try? Data(contentsOf: folder.appendingPathComponent(CohereInstalled.file)),
              let marker = try? decoder.decode(CohereInstalled.self, from: data),
              marker.repository == spec.repository, marker.revision == spec.revision,
              marker.format == CohereInstalled.currentFormat else { return nil }
        // A marker from an earlier build may record a file the install now refuses.
        for name in CohereSpec.installedFiles {
            guard let size = wholeSize(of: name), marker.sizes[name] == size else { return nil }
        }
        return folder
    }

    /// Bytes of the regular file `name` in the model's folder, when it is not empty and, for a file kept as downloaded,
    /// at the size it was checked at.
    private func wholeSize(of name: String) -> Int64? {
        let values = try? folder.appendingPathComponent(name).resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard values?.isRegularFile == true, let size = values?.fileSize.map(Int64.init), size > 0,
              spec.files.first(where: { $0.name == name }).map({ $0.size == size }) ?? true else { return nil }
        return size
    }
}

/// One recording's live transcriber. Waits for the slot while another model is loaded.
actor CohereLiveTranscriber: LiveTranscriber {
    private let slot: ModelSlot
    private let spec: CohereSpec
    private let loader: @Sendable (URL, Int) async throws -> any CohereSession
    private let folder: @Sendable () async throws -> URL
    private var session: (any CohereSession)?
    private var holding = false

    init(slot: ModelSlot, spec: CohereSpec, loader: @escaping @Sendable (URL, Int) async throws -> any CohereSession,
         folder: @escaping @Sendable () async throws -> URL) {
        self.slot = slot; self.spec = spec; self.loader = loader; self.folder = folder
    }

    nonisolated func identity(language: String) -> TranscriberIdentity {
        spec.identity(language: language, chunking: "utterance")
    }

    /// `CohereSession` returns one segment per window of up to 35 s.
    nonisolated var timesSegmentsWithinInput: Bool { false }

    /// `load` and `unload` are called by one task in turn, never concurrently.
    func load() async throws {
        guard !holding else { return }
        _ = try await folder()
        try await slot.acquire()
        holding = true
        do {
            try Task.checkCancellation()
            // Checked again: the model can be removed while this waits for the slot.
            session = try await loader(try await folder(), CohereMLXSession.liveCacheLimit)
        } catch {
            holding = false
            await slot.release()
            throw error
        }
    }

    func transcribe(_ samples: [Float], language: String) async throws -> [EngineSegmentDTO] {
        guard let session else { throw TranscriberError.modelNotInstalled }
        var segments: [EngineSegmentDTO] = []
        for window in CohereWindows.split(samples) where !window.isSilent {
            segments += window.placed(try await session.transcribe(window.samples, language: language))
        }
        return segments
    }

    func unload() async {
        let loaded = session
        session = nil
        await loaded?.unload()
        if holding { holding = false; await slot.release() }
    }
}
