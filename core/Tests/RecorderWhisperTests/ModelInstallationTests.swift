import Foundation
import RecorderCore
import Testing
@testable import RecorderWhisper

private let variant = "openai_whisper-tiny"

private func modelRoot() throws -> URL {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return root
}

/// Where WhisperKit puts this variant, and the tokenizer it resolves, under its download base.
private let variantPath = "models/argmaxinc/whisperkit-coreml/\(variant)", tokenizerPath = "models/openai/whisper-tiny"

private func modelFiles(_ base: URL, model: String = "model", tokenizer: String = "tokenizer") throws -> (model: URL, tokenizer: URL) {
    let folder = base.appendingPathComponent(model), tokenizer = base.appendingPathComponent(tokenizer)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(at: tokenizer, withIntermediateDirectories: true)
    for entry in ModelSpec.requiredEntries {
        let url = folder.appendingPathComponent(entry)
        if entry.hasSuffix(".mlmodelc") { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
        else { try Data("{}".utf8).write(to: url) }
    }
    for entry in ModelSpec.tokenizerEntries { try Data("{}".utf8).write(to: tokenizer.appendingPathComponent(entry)) }
    return (folder, tokenizer)
}

private func writeMarker(_ base: URL, folder: URL, tokenizer: URL, modelVariant: String = variant) throws {
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    let root = base.path + "/"
    let modelPath = folder.path.hasPrefix(root) ? String(folder.path.dropFirst(root.count)) : folder.path
    let tokenizerPath = tokenizer.path.hasPrefix(root) ? String(tokenizer.path.dropFirst(root.count)) : tokenizer.path
    let marker = WhisperKitEngine.InstalledModel(variant: modelVariant, folder: modelPath, tokenizerFolder: tokenizerPath, installedAt: Date(timeIntervalSince1970: 1000))
    try encoder.encode(marker).write(to: base.appendingPathComponent(ModelSpec.installMarker), options: .atomic)
}

private func writePathMarker(_ base: URL, folder: String, tokenizer: String) throws {
    let object = ["variant": variant, "folder": folder, "tokenizerFolder": tokenizer,
                  "installedAt": "2026-11-10T00:00:00Z"]
    try JSONSerialization.data(withJSONObject: object).write(to: base.appendingPathComponent(ModelSpec.installMarker))
}

@Test func modelStatusRelativeMarkerSurvivesBaseRename() async throws {
    let root = try modelRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let base = root.appendingPathComponent("before/Models")
    _ = try modelFiles(base)
    try writePathMarker(base, folder: "model", tokenizer: "tokenizer")
    #expect(await WhisperKitEngine(base: base, variant: variant, slot: ModelSlot()).status() == .ready)
    let moved = root.appendingPathComponent("renamed")
    try FileManager.default.moveItem(at: base.deletingLastPathComponent(), to: moved)
    #expect(await WhisperKitEngine(base: moved.appendingPathComponent("Models"), variant: variant, slot: ModelSlot()).status() == .ready)
}

@Test func modelStatusReadsLegacyAbsoluteMarkerWithoutRewritingIt() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let (folder, tokenizer) = try modelFiles(base)
    for (modelPath, tokenizerPath) in [
        (folder.absoluteString, tokenizer.absoluteString),
        ("file:///old/Library/Application%20Support/InterviewRecorder/Models/model/",
         "file:///old/Library/Application%20Support/InterviewRecorder/Models/tokenizer/")
    ] {
        try writePathMarker(base, folder: modelPath, tokenizer: tokenizerPath)
        let markerURL = base.appendingPathComponent(ModelSpec.installMarker)
        let before = try Data(contentsOf: markerURL)
        #expect(await WhisperKitEngine(base: base, variant: variant, slot: ModelSlot()).status() == .ready)
        #expect(try Data(contentsOf: markerURL) == before)
    }
}

@Test func modelStatusRejectsAbsoluteAndRelativeEscapes() async throws {
    let root = try modelRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let base = root.appendingPathComponent("base")
    _ = try modelFiles(base)
    let outside = root.appendingPathComponent("outside")
    let (folder, tokenizer) = try modelFiles(outside)
    for (modelPath, tokenizerPath) in [
        (folder.absoluteString, tokenizer.absoluteString),
        (folder.path, tokenizer.path),
        ("../outside/model", "tokenizer"),
        ("model", "../outside/tokenizer"),
        ("file:///old/InterviewRecorder/Models/../outside/model", "tokenizer")
    ] {
        try writePathMarker(base, folder: modelPath, tokenizer: tokenizerPath)
        #expect(await WhisperKitEngine(base: base, variant: variant, slot: ModelSlot()).status() == .notInstalled)
    }
}

private final class InstallEvents: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [ModelStatus] = []
    func append(_ value: ModelStatus) { lock.withLock { values.append(value) } }
    var statuses: [ModelStatus] { lock.withLock { values } }
}

private actor InstallerGate {
    var entered = false
    var continuation: CheckedContinuation<Void, Never>?
    func wait() async { entered = true; await withCheckedContinuation { continuation = $0 } }
    func release() { continuation?.resume(); continuation = nil }
}

private actor FakeInstaller {
    let folder: URL
    let tokenizer: URL
    var downloads = 0
    var prewarms = 0
    var failDownload = false
    var failPrewarm = false
    var downloadGate: InstallerGate?
    var prewarmGate: InstallerGate?
    init(folder: URL, tokenizer: URL) { self.folder = folder; self.tokenizer = tokenizer }
    func configure(failDownload: Bool = false, failPrewarm: Bool = false, downloadGate: InstallerGate? = nil, prewarmGate: InstallerGate? = nil) {
        self.failDownload = failDownload; self.failPrewarm = failPrewarm
        self.downloadGate = downloadGate; self.prewarmGate = prewarmGate
    }
    func download(_ selected: String, base: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
        downloads += 1
        #expect(selected == variant)
        progress(-1); progress(0.5); progress(2); progress(.nan)
        await downloadGate?.wait()
        if failDownload { throw CocoaError(.fileReadUnknown) }
        return folder
    }
    func prewarm(_ folder: URL, base: URL) async throws -> URL {
        prewarms += 1
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent(ModelSpec.installMarker).path))
        await prewarmGate?.wait()
        if failPrewarm { throw CocoaError(.fileReadCorruptFile) }
        return tokenizer
    }
}

private func engine(_ base: URL, _ fake: FakeInstaller, slot: ModelSlot = ModelSlot()) -> WhisperKitEngine {
    WhisperKitEngine(base: base, model: .turbo(variant: variant), slot: slot,
        download: { try await fake.download($0, base: $1, progress: $2) }, prewarm: { try await fake.prewarm($0, base: $1) })
}

private func waitForGate(_ gate: InstallerGate) async {
    for _ in 0..<10000 { if await gate.entered { return }; await Task.yield() }
    Issue.record("install gate was not reached")
}

private func waitForWaiter(_ slot: ModelSlot) async {
    for _ in 0..<10000 { if await slot.waiting == 1 { return }; await Task.yield() }
    Issue.record("nothing waits for the slot")
}

@Test func modelStatusRequiresMatchingMarkerAndEveryModelAndTokenizerEntry() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let (folder, tokenizer) = try modelFiles(base)
    let engine = WhisperKitEngine(base: base, variant: variant, slot: ModelSlot())
    #expect(await engine.status() == .notInstalled)
    try writeMarker(base, folder: folder, tokenizer: tokenizer, modelVariant: "wrong-variant")
    #expect(await engine.status() == .notInstalled)
    try writeMarker(base, folder: folder, tokenizer: tokenizer)
    #expect(await engine.status() == .ready)
    for (parent, entries) in [(folder, ModelSpec.requiredEntries), (tokenizer, ModelSpec.tokenizerEntries)] {
        for entry in entries {
            let url = parent.appendingPathComponent(entry), backup = parent.appendingPathComponent(entry + ".held")
            try FileManager.default.moveItem(at: url, to: backup)
            #expect(await engine.status() == .notInstalled)
            try FileManager.default.moveItem(at: backup, to: url)
            #expect(await engine.status() == .ready)
        }
    }
}

@Test func modelStatusRejectsCorruptMarkerAndPathsOutsideBase() async throws {
    let base = try modelRoot(), outside = try modelRoot()
    defer { try? FileManager.default.removeItem(at: base); try? FileManager.default.removeItem(at: outside) }
    let (folder, tokenizer) = try modelFiles(outside)
    let engine = WhisperKitEngine(base: base, variant: variant, slot: ModelSlot())
    try Data("bad".utf8).write(to: base.appendingPathComponent(ModelSpec.installMarker))
    #expect(await engine.status() == .notInstalled)
    try writeMarker(base, folder: folder, tokenizer: tokenizer)
    #expect(await engine.status() == .notInstalled)
    let link = base.appendingPathComponent("escape")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
    try writeMarker(base, folder: link, tokenizer: tokenizer)
    #expect(await engine.status() == .notInstalled)
}

@Test func modelInstallWritesMarkerLastAndReportsBoundedProgress() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let (folder, tokenizer) = try modelFiles(base)
    let fake = FakeInstaller(folder: folder, tokenizer: tokenizer), events = InstallEvents()
    let engine = engine(base, fake)
    try await engine.install { events.append($0) }
    #expect(events.statuses == [.downloading(fraction: 0), .downloading(fraction: 0), .downloading(fraction: 0.5),
                               .downloading(fraction: 1), .optimizing, .ready])
    #expect(await engine.status() == .ready)
    let decoder = JSONDecoder(); decoder.dateDecodingStrategy = .iso8601
    let marker = try decoder.decode(WhisperKitEngine.InstalledModel.self,
        from: Data(contentsOf: base.appendingPathComponent(ModelSpec.installMarker)))
    #expect(marker.folder == "model")
    #expect(marker.tokenizerFolder == "tokenizer")
    try await engine.install { events.append($0) }
    #expect(await fake.downloads == 1)
    #expect(await fake.prewarms == 1)
    #expect(engine.identity(language: "ja").model == variant)
}

@Test func modelInstallDownloadAndPrewarmFailureLeaveNoMarker() async throws {
    for downloadFails in [true, false] {
        let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
        let (folder, tokenizer) = try modelFiles(base)
        let fake = FakeInstaller(folder: folder, tokenizer: tokenizer)
        await fake.configure(failDownload: downloadFails, failPrewarm: !downloadFails)
        let engine = engine(base, fake)
        await #expect(throws: CocoaError.self) { try await engine.install { _ in } }
        #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent(ModelSpec.installMarker).path))
        #expect(await engine.status() == .notInstalled)
        #expect(FileManager.default.fileExists(atPath: folder.path))
    }
}

@Test func modelInstallRejectsMissingModelBeforePrewarmAndMissingTokenizerAfterPrewarm() async throws {
    for missingModel in [true, false] {
        let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
        let (folder, tokenizer) = try modelFiles(base)
        try FileManager.default.removeItem(at: (missingModel ? folder : tokenizer).appendingPathComponent(missingModel ? "config.json" : "tokenizer.json"))
        let fake = FakeInstaller(folder: folder, tokenizer: tokenizer)
        let engine = engine(base, fake)
        await #expect(throws: (any Error).self) { try await engine.install { _ in } }
        #expect(await fake.prewarms == (missingModel ? 0 : 1))
        #expect(await engine.status() == .notInstalled)
    }
}

@Test func modelInstallCancellationDuringDownloadRetainsCacheAndAllowsRetry() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let (folder, tokenizer) = try modelFiles(base)
    let fake = FakeInstaller(folder: folder, tokenizer: tokenizer), gate = InstallerGate()
    await fake.configure(downloadGate: gate)
    let engine = engine(base, fake)
    let task = Task { try await engine.install { _ in } }
    await waitForGate(gate)
    task.cancel(); await gate.release()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(await engine.status() == .notInstalled)
    #expect(await fake.prewarms == 0)
    #expect(FileManager.default.fileExists(atPath: folder.path))
    await fake.configure()
    try await engine.install { _ in }
    #expect(await engine.status() == .ready)
    #expect(await fake.downloads == 2)
}

@Test func modelInstallCancellationDuringPrewarmDoesNotMarkReady() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let (folder, tokenizer) = try modelFiles(base)
    let fake = FakeInstaller(folder: folder, tokenizer: tokenizer), gate = InstallerGate(), events = InstallEvents()
    await fake.configure(prewarmGate: gate)
    let engine = engine(base, fake)
    let task = Task { try await engine.install { events.append($0) } }
    await waitForGate(gate)
    task.cancel(); await gate.release()
    await #expect(throws: CancellationError.self) { try await task.value }
    #expect(!events.statuses.contains(.ready))
    #expect(await engine.status() == .notInstalled)
}

@Test func modelInstallConcurrentRequestsShareOneDownload() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let (folder, tokenizer) = try modelFiles(base)
    let fake = FakeInstaller(folder: folder, tokenizer: tokenizer), gate = InstallerGate()
    await fake.configure(downloadGate: gate)
    let engine = engine(base, fake)
    let first = Task { try await engine.install { _ in } }
    await waitForGate(gate)
    let second = Task { try await engine.install { _ in } }
    await gate.release()
    try await first.value; try await second.value
    #expect(await fake.downloads == 1)
    #expect(await fake.prewarms == 1)
}

// The prewarm loads the model, so it queues behind whoever holds the slot (a transcription, a recording's live model).
@Test func anInstallsPrewarmWaitsWhileAnotherHolderHasTheSlot() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let (folder, tokenizer) = try modelFiles(base)
    let fake = FakeInstaller(folder: folder, tokenizer: tokenizer), events = InstallEvents()
    let slot = ModelSlot()
    let engine = engine(base, fake, slot: slot)
    try await slot.acquire()
    let installing = Task { try await engine.install { events.append($0) } }
    for _ in 0..<10000 { if await slot.waiting == 1 { break }; await Task.yield() }
    #expect(await slot.waiting == 1)
    #expect(await fake.prewarms == 0)
    #expect(events.statuses.last == .optimizing)
    #expect(await engine.status() == .notInstalled)
    await slot.release()
    try await installing.value
    #expect(await fake.prewarms == 1)
    #expect(await engine.status() == .ready)
}

@Test func modelMissingTokenizerFailsTranscriptionWithoutDownload() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let (folder, tokenizer) = try modelFiles(base)
    try writeMarker(base, folder: folder, tokenizer: tokenizer)
    try FileManager.default.removeItem(at: tokenizer.appendingPathComponent("tokenizer.json"))
    let fake = FakeInstaller(folder: folder, tokenizer: tokenizer), engine = engine(base, fake)
    await #expect(throws: TranscriberError.modelNotInstalled) {
        try await engine.transcribe(.init(audio: .init(), language: "ja"), progress: { _, _ in })
    }
    #expect(await fake.downloads == 0)
    #expect(await fake.prewarms == 0)
}

@Test func localTokenizerMissingOrCorruptFilesFailWithoutHubFallback() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    await #expect(throws: (any Error).self) { try await LocalWhisperTokenizer.load(from: base) }
    try Data("bad".utf8).write(to: base.appendingPathComponent("tokenizer.json"))
    try Data("{}".utf8).write(to: base.appendingPathComponent("tokenizer_config.json"))
    await #expect(throws: (any Error).self) { try await LocalWhisperTokenizer.load(from: base) }
}

private let whisperSpecials = ["<|endoftext|>", "<|en|>", "<|ja|>", "<|nospeech|>", "<|notimestamps|>",
                                "<|startofprev|>", "<|startoftranscript|>", "<|transcribe|>", "<|translate|>", "<|0.00|>"]

/// Writes a tokenizer laid out as Whisper's: `specials` from id 256 only as added tokens, after the complete GPT-2 byte
/// alphabet with no merges, which exercises multi-token Japanese UTF-8, and `<|endoftext|>` as the unknown token.
private func writeTokenizer(to base: URL, specials: [String] = whisperSpecials) throws {
    let direct = Array(33...126) + Array(161...172) + Array(174...255)
    var alphabet = Dictionary(uniqueKeysWithValues: direct.map { ($0, $0) })
    var next = 256
    for byte in 0..<256 where alphabet[byte] == nil { alphabet[byte] = next; next += 1 }
    let vocab = Dictionary(uniqueKeysWithValues: alphabet.map { (String(UnicodeScalar($0.value)!), $0.key) })
    let data: [String: Any] = [
        "model": ["type": "BPE", "vocab": vocab, "merges": []],
        "added_tokens": specials.enumerated().map { ["id": $0.offset + 256, "content": $0.element, "special": true] as [String: Any] },
        "pre_tokenizer": ["type": "ByteLevel", "add_prefix_space": false, "trim_offsets": true, "use_regex": true],
        "decoder": ["type": "ByteLevel"]
    ]
    try JSONSerialization.data(withJSONObject: data).write(to: base.appendingPathComponent("tokenizer.json"))
    try Data(#"{"tokenizer_class":"WhisperTokenizer","clean_up_tokenization_spaces":false,"unk_token":"<|endoftext|>"}"#.utf8)
        .write(to: base.appendingPathComponent("tokenizer_config.json"))
}

@Test func localTokenizerLoadsSyntheticFilesAndPreservesTokenGroups() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    try writeTokenizer(to: base)
    let tokenizer = try await LocalWhisperTokenizer.load(from: base)
    #expect(tokenizer.specialTokens.endToken == 256)
    #expect(tokenizer.allLanguageTokens == [257, 258])
    for text in ["ab ab", "はい、日本語です。", "a�日本語b"] {
        let ids = tokenizer.encode(text: text)
        #expect(tokenizer.decode(tokens: ids) == text)
        let split = tokenizer.splitToWordTokens(tokenIds: ids)
        #expect(split.words.joined() == text)
        #expect(split.wordTokens.flatMap { $0 } == ids)
    }
}

// Every file is there, so the model is installed and installing returns at once. Saying it is not would offer that
// install, and the live transcript and the after-recording job would fail the same way after it.
@Test func aTokenizerWithoutAWhisperTokenIsBrokenNotMissing() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let (folder, tokenizer) = try modelFiles(base)
    try writeMarker(base, folder: folder, tokenizer: tokenizer)
    try writeTokenizer(to: tokenizer, specials: whisperSpecials.filter { $0 != "<|nospeech|>" })
    #expect(await WhisperKitEngine(base: base, variant: variant, slot: ModelSlot()).status() == .ready)

    let error = await #expect(throws: TranscriberError.self) { try await LocalWhisperTokenizer.load(from: tokenizer) }
    #expect(error != nil && error != .modelNotInstalled)
}

/// `base` also holds the Cohere models and, in an old install, other folders. Whatever else is in it is kept.
private func neighbours(_ base: URL) throws -> [URL] {
    let cohere = base.appendingPathComponent("Cohere/nano"), other = base.appendingPathComponent("other")
    for folder in [cohere, other] { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
    let files = [cohere.appendingPathComponent("model.safetensors"), cohere.appendingPathComponent("installed.json"),
                 other.appendingPathComponent("keep.txt")]
    for file in files { try Data("keep".utf8).write(to: file) }
    return files
}

// The tokenizer is kept: WhisperKit keeps one for every variant of a Whisper model.
@Test func removalDeletesTheVariantsFolderAndNothingElse() async throws {
    let legacy = "file:///old/Library/Application%20Support/InterviewRecorder/Models/"
    for (modelPath, tokenizerMarkerPath) in [
        (variantPath, tokenizerPath),
        (legacy + variantPath + "/", legacy + tokenizerPath + "/"),
    ] {
        let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
        let (folder, tokenizer) = try modelFiles(base, model: variantPath, tokenizer: tokenizerPath)
        let kept = try neighbours(base) + [tokenizer]
        try writePathMarker(base, folder: modelPath, tokenizer: tokenizerMarkerPath)
        let engine = WhisperKitEngine(base: base, variant: variant, slot: ModelSlot())
        #expect(await engine.status() == .ready)

        try await engine.remove(check: {})
        #expect(await engine.status() == .notInstalled)
        for url in [folder, base.appendingPathComponent(ModelSpec.installMarker)] {
            #expect(!FileManager.default.fileExists(atPath: url.path))
        }
        #expect(FileManager.default.fileExists(atPath: base.path))
        for url in kept { #expect(FileManager.default.fileExists(atPath: url.path)) }
        try await engine.remove(check: {})
    }
}

// An old absolute path, read under `base`, can name another variant's folder there. Every variant has the same file
// names, so that folder passes the install check, but it is not this variant's.
@Test func removalLeavesAnotherVariantsFolderTheMarkerNames() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let other = "models/argmaxinc/whisperkit-coreml/openai_whisper-base"
    let (folder, tokenizer) = try modelFiles(base, model: other, tokenizer: tokenizerPath)
    try writePathMarker(base, folder: "file:///old/Library/Application%20Support/InterviewRecorder/Models/\(other)/",
                        tokenizer: tokenizerPath)
    let engine = WhisperKitEngine(base: base, variant: variant, slot: ModelSlot())
    #expect(await engine.status() == .ready)

    try await engine.remove(check: {})
    #expect(await engine.status() == .notInstalled)
    for entry in ModelSpec.requiredEntries {
        #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent(entry).path))
    }
    #expect(FileManager.default.fileExists(atPath: tokenizer.path))
}

// A removal cut short after the marker went leaves the variant's folder with no marker. Removing again deletes it.
@Test func removalDeletesWhatARemovalCutShortLeft() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let (folder, tokenizer) = try modelFiles(base, model: variantPath, tokenizer: tokenizerPath)
    let engine = WhisperKitEngine(base: base, variant: variant, slot: ModelSlot())
    #expect(await engine.status() == .notInstalled)
    #expect(await engine.hasFiles())

    try await engine.remove(check: {})
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    #expect(await !engine.hasFiles())
    #expect(FileManager.default.fileExists(atPath: tokenizer.path))
}

// A failed download leaves its partial files and their metadata in HubApi's cache, beside the variant's folder.
@Test func removalDeletesTheVariantsPartialDownloads() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let cache = base.appendingPathComponent("models/argmaxinc/whisperkit-coreml/.cache/huggingface/download")
    let partial = cache.appendingPathComponent("\(variant)/AudioEncoder.mlmodelc/weights/weight.bin.0a1b.incomplete")
    let others = cache.appendingPathComponent("openai_whisper-base/AudioEncoder.mlmodelc/weights/weight.bin.2c3d.incomplete")
    for url in [partial, others] {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("part".utf8).write(to: url)
    }
    let engine = WhisperKitEngine(base: base, variant: variant, slot: ModelSlot())
    #expect(await engine.hasFiles())

    try await engine.remove(check: {})
    #expect(!FileManager.default.fileExists(atPath: cache.appendingPathComponent(variant).path))
    #expect(FileManager.default.fileExists(atPath: others.path))
    #expect(await !engine.hasFiles())
}

// WhisperKit downloads a variant to the repo's folder whose name ends with it, so a Debug `IR_MODEL_VARIANT` of `tiny`
// installs openai_whisper-tiny. The removal deletes that folder and its partial downloads.
@Test func removalDeletesTheFolderWhisperKitPutTheVariantIn() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let (folder, tokenizer) = try modelFiles(base, model: variantPath, tokenizer: tokenizerPath)
    let partials = base.appendingPathComponent("models/argmaxinc/whisperkit-coreml/.cache/huggingface/download/\(variant)")
    try FileManager.default.createDirectory(at: partials, withIntermediateDirectories: true)
    try Data("meta".utf8).write(to: partials.appendingPathComponent("config.json.metadata"))
    let engine = WhisperKitEngine(base: base, model: .turbo(variant: "tiny"), slot: ModelSlot(),
                                  download: { _, _, _ in folder }, prewarm: { _, _ in tokenizer })
    try await engine.install { _ in }
    #expect(await engine.status() == .ready)

    try await engine.remove(check: {})
    #expect(!FileManager.default.fileExists(atPath: folder.path))
    #expect(!FileManager.default.fileExists(atPath: partials.path))
    #expect(await !engine.hasFiles())
    #expect(FileManager.default.fileExists(atPath: tokenizer.path))
}

/// Where WhisperKit puts the repo's folder `name`, and where HubApi keeps the partial downloads of it.
private func repoFolder(_ base: URL, _ name: String) throws -> (folder: URL, partials: URL) {
    let repo = "models/argmaxinc/whisperkit-coreml"
    let (folder, _) = try modelFiles(base, model: "\(repo)/\(name)", tokenizer: tokenizerPath)
    let partials = base.appendingPathComponent("\(repo)/.cache/huggingface/download/\(name)")
    try FileManager.default.createDirectory(at: partials, withIntermediateDirectories: true)
    try Data("meta".utf8).write(to: partials.appendingPathComponent("config.json.metadata"))
    return (folder, partials)
}

private func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

// The marker is gone after a removal cut short, or an install that stopped before it was written. The folder is found
// by the variant alone: `tiny` is openai's, and the default is the repo's folder of the same name.
@Test(arguments: [("tiny", "openai_whisper-tiny"), ("large-v3", "openai_whisper-large-v3"),
                  ("distil-whisper_distil-large-v3", "distil-whisper_distil-large-v3"),
                  (ModelSpec.defaultVariant, "openai_whisper-large-v3-v20240930_turbo")])
func aVariantWithoutItsMarkerStillFindsItsFolder(_ chosen: String, _ name: String) async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let own = try repoFolder(base, name), other = try repoFolder(base, "openai_whisper-base")
    let engine = WhisperKitEngine(base: base, variant: chosen, slot: ModelSlot())
    #expect(await engine.hasFiles())

    try await engine.remove(check: {})
    #expect(!exists(own.folder) && !exists(own.partials))
    #expect(exists(other.folder) && exists(other.partials))
    #expect(await !engine.hasFiles())
}

// WhisperKit takes openai's folder for `large-v3`, though `distil-whisper_distil-large-v3` ends the same. A marker that
// is old or edited can name the other one. It is not this variant's to delete.
@Test func removalLeavesAFolderThatOnlyEndsLikeTheVariant() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let own = try repoFolder(base, "openai_whisper-large-v3"), lookalike = try repoFolder(base, "distil-whisper_distil-large-v3")
    try writeMarker(base, folder: lookalike.folder, tokenizer: base.appendingPathComponent(tokenizerPath), modelVariant: "large-v3")
    let engine = WhisperKitEngine(base: base, variant: "large-v3", slot: ModelSlot())

    try await engine.remove(check: {})
    #expect(!exists(own.folder) && !exists(own.partials))
    #expect(exists(lookalike.folder) && exists(lookalike.partials))
    #expect(!exists(base.appendingPathComponent(ModelSpec.installMarker)))
}

// A variant with no known folder is refused, not guessed: `distil-large-v3` is the distil folder in WhisperKit, which
// has to be told by the repo's listing. `.cache` holds every variant's partial downloads, and a variant named so is no
// variant's folder.
@Test(arguments: [".cache", "..", "distil-large-v3"])
func aVariantWithNoKnownFolderIsRefused(_ name: String) async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let own = try repoFolder(base, variant), distil = try repoFolder(base, "distil-whisper_distil-large-v3")
    let engine = WhisperKitEngine(base: base, variant: name, slot: ModelSlot())
    #expect(await !engine.hasFiles())

    await #expect(throws: TranscriberError.self) { try await engine.remove(check: {}) }
    #expect(exists(own.folder) && exists(own.partials))
    #expect(exists(distil.folder) && exists(distil.partials))
}

// Another variant's marker is not this engine's to delete. This variant's marker goes even when it points outside
// `base`, and what it points at stays.
@Test func removalKeepsAnotherVariantsMarkerAndWhatLiesOutsideBase() async throws {
    let root = try modelRoot(); defer { try? FileManager.default.removeItem(at: root) }
    let base = root.appendingPathComponent("base"), outside = root.appendingPathComponent("outside")
    let (folder, tokenizer) = try modelFiles(base)
    let (outsideFolder, outsideTokenizer) = try modelFiles(outside)
    let marker = base.appendingPathComponent(ModelSpec.installMarker)
    let engine = WhisperKitEngine(base: base, variant: variant, slot: ModelSlot())

    try writeMarker(base, folder: folder, tokenizer: tokenizer, modelVariant: "another-variant")
    try await engine.remove(check: {})
    #expect(FileManager.default.fileExists(atPath: marker.path))
    #expect(FileManager.default.fileExists(atPath: folder.path))

    try writePathMarker(base, folder: "../outside/model", tokenizer: "../outside/tokenizer")
    try await engine.remove(check: {})
    #expect(!FileManager.default.fileExists(atPath: marker.path))
    #expect(FileManager.default.fileExists(atPath: outsideFolder.path))
    #expect(FileManager.default.fileExists(atPath: outsideTokenizer.path))
}

// A marker that names this variant is its own, whole or not. Here the tokenizer is gone and the marker's old absolute
// path names another variant's folder. The removal deletes the marker, so the model does not come back with the
// tokenizer.
@Test func removalDeletesThisVariantsMarkerOfABrokenInstall() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let other = "models/argmaxinc/whisperkit-coreml/openai_whisper-base"
    let (folder, tokenizer) = try modelFiles(base, model: other, tokenizer: tokenizerPath)
    try writePathMarker(base, folder: "file:///old/Library/Application%20Support/InterviewRecorder/Models/\(other)/",
                        tokenizer: tokenizerPath)
    let tokenizerFile = tokenizer.appendingPathComponent("tokenizer.json"), held = base.appendingPathComponent("held.json")
    try FileManager.default.moveItem(at: tokenizerFile, to: held)
    let engine = WhisperKitEngine(base: base, variant: variant, slot: ModelSlot())
    #expect(await engine.status() == .notInstalled)
    #expect(await engine.hasFiles())

    try await engine.remove(check: {})
    #expect(await !engine.hasFiles())
    try FileManager.default.moveItem(at: held, to: tokenizerFile)
    #expect(await engine.status() == .notInstalled)
    #expect(FileManager.default.fileExists(atPath: folder.appendingPathComponent("config.json").path))
}

private actor Checks {
    var count = 0
    func add() { count += 1 }
}

/// Nobody holds `slot`: a new holder gets it at once.
private func expectFree(_ slot: ModelSlot) async {
    let acquired = Checks()
    let taking = Task { try await slot.acquire(); await acquired.add() }
    for _ in 0..<10000 { if await acquired.count == 1 { await slot.release(); return }; await Task.yield() }
    taking.cancel(); Issue.record("The slot is still held")
}

// Its load holds the slot, so removal waits for it instead of deleting files a loaded model may still read. The removal
// asks again once it holds the slot.
@Test func removalWaitsForTheSlot() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let (folder, tokenizer) = try modelFiles(base)
    try writeMarker(base, folder: folder, tokenizer: tokenizer)
    let slot = ModelSlot(), engine = WhisperKitEngine(base: base, variant: variant, slot: slot)
    try await slot.acquire()
    let checks = Checks()
    let removing = Task { try await engine.remove(check: { await checks.add() }) }
    await waitForWaiter(slot)
    #expect(await engine.status() == .ready)
    #expect(await checks.count == 0)
    await slot.release()
    try await removing.value
    #expect(await checks.count == 1)
    #expect(await engine.status() == .notInstalled)
}

@Test func removalCalledOffByItsCheckKeepsTheModel() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let (folder, tokenizer) = try modelFiles(base, model: variantPath, tokenizer: tokenizerPath)
    try writeMarker(base, folder: folder, tokenizer: tokenizer)
    let slot = ModelSlot(), engine = WhisperKitEngine(base: base, variant: variant, slot: slot)
    await #expect(throws: TranscriberError.cancelled) { try await engine.remove(check: { throw TranscriberError.cancelled }) }
    #expect(await engine.status() == .ready)
    await expectFree(slot)
}

@Test func removalIsRefusedWhileTheModelInstalls() async throws {
    let base = try modelRoot(); defer { try? FileManager.default.removeItem(at: base) }
    let (folder, tokenizer) = try modelFiles(base)
    let fake = FakeInstaller(folder: folder, tokenizer: tokenizer), gate = InstallerGate()
    await fake.configure(prewarmGate: gate)
    let engine = engine(base, fake)
    let installing = Task { try await engine.install { _ in } }
    await waitForGate(gate)
    await #expect(throws: TranscriberError.modelInUse) { try await engine.remove(check: {}) }
    #expect(FileManager.default.fileExists(atPath: folder.path))
    await gate.release()
    try await installing.value
    #expect(await engine.status() == .ready)
}
