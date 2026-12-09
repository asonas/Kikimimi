import CryptoKit
import Foundation
import RecorderCore
import Testing
@testable import RecorderCohere
@testable import RecorderWhisper

private let contents: [String: Data] = [
    "config.json": Data(#"{"model":"test"}"#.utf8),
    "processor_config.json": Data(#"{"sampling_rate":16000}"#.utf8),
    "tokenizer.json": Data(#"{"model":{"type":"BPE"}}"#.utf8),
    "model.safetensors": Data(repeating: 7, count: 4_096),
]

private func pinned(_ name: String) -> CohereFile {
    let data = contents[name]!
    return CohereFile(name: name, size: Int64(data.count),
                      sha256: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
}

private let spec = CohereSpec(repository: "test/cohere", revision: "0123456789abcdef0123456789abcdef01234567", folder: "nano",
                              weights: pinned("model.safetensors"),
                              files: [pinned("config.json"), pinned("processor_config.json"), pinned("tokenizer.json")],
                              diskBytes: 2_048)

enum InstallStep: String, Sendable { case download, convert }
/// A conversion that returns but leaves the model incomplete.
enum ConversionMishap: Sendable { case removesTokenizer, writesNothing }

/// Serves `contents` and converts by writing a fixed file. Notes whether the marker existed at any step.
private actor FakeInstaller {
    let folder: URL
    var downloads: [String] = []
    var conversions: [URL] = []
    var sawMarker = false
    private var failures: Set<InstallStep> = []
    private var corrupt: String?
    private var gated: InstallStep?
    private var mishap: ConversionMishap?
    private var gate: CheckedContinuation<Void, Never>?
    var waiting: InstallStep?

    init(base: URL) { folder = base.appendingPathComponent("Cohere/nano") }

    func configure(failing: Set<InstallStep> = [], corrupt: String? = nil, gated: InstallStep? = nil,
                   mishap: ConversionMishap? = nil) {
        failures = failing; self.corrupt = corrupt; self.gated = gated; self.mishap = mishap
    }
    func open() { gate?.resume(); gate = nil; waiting = nil }

    func download(_ source: URL, to destination: URL, received: @Sendable (Int64) -> Void) async throws {
        let name = source.lastPathComponent
        downloads.append(name)
        try await step(.download)
        var data = contents[name]!
        if name == corrupt { data[0] ^= 0xff }
        received(Int64(data.count / 2)); received(Int64(data.count))
        try data.write(to: destination)
    }

    func convert(_ source: URL, to destination: URL) async throws {
        conversions.append(source)
        try await step(.convert)
        if mishap == .removesTokenizer { try FileManager.default.removeItem(at: folder.appendingPathComponent("tokenizer.json")) }
        try (mishap == .writesNothing ? Data() : Data("converted".utf8)).write(to: destination)
    }

    private func step(_ step: InstallStep) async throws {
        if FileManager.default.fileExists(atPath: folder.appendingPathComponent(CohereInstalled.file).path) { sawMarker = true }
        if gated == step {
            gated = nil
            await withTaskCancellationHandler {
                await withCheckedContinuation { gate = $0; waiting = step }
            } onCancel: { Task { await self.open() } }
        }
        try Task.checkCancellation()
        if failures.contains(step) { throw TranscriberError.engine("\(step) failed") }
    }
}

private final class Statuses: @unchecked Sendable {
    private let lock = NSLock()
    private var all: [ModelStatus] = []
    func append(_ status: ModelStatus) { lock.withLock { all.append(status) } }
    var values: [ModelStatus] { lock.withLock { all } }
}

private func modelBase() throws -> URL {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
    return base
}

private func engine(_ base: URL, _ fake: FakeInstaller, slot: ModelSlot = ModelSlot()) -> CohereEngine {
    CohereEngine(spec: spec, base: base, slot: slot,
                 download: { try await fake.download($0, to: $1, received: $2) },
                 convert: { try await fake.convert($0, to: $1) })
}

private func files(_ base: URL) throws -> Set<String> {
    Set(try FileManager.default.contentsOfDirectory(atPath: base.appendingPathComponent("Cohere/nano").path))
}

@Test func cohereInstallWritesTheMarkerLastAndKeepsOnlyTheConvertedWeights() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let fake = FakeInstaller(base: base), statuses = Statuses()
    let engine = engine(base, fake)
    try await engine.install(progress: statuses.append)

    #expect(await engine.status() == .ready)
    #expect(await fake.sawMarker == false)
    #expect(await fake.downloads == ["config.json", "processor_config.json", "tokenizer.json", "model.safetensors"])
    #expect(await fake.conversions.map(\.lastPathComponent) == [CohereSpec.originalWeights])
    #expect(try files(base) == ["config.json", "processor_config.json", "tokenizer.json", "model.safetensors", "installed.json"])
    let weights = base.appendingPathComponent("Cohere/nano/model.safetensors")
    #expect(try Data(contentsOf: weights) == Data("converted".utf8))

    let values = statuses.values
    let fractions = values.compactMap { if case .downloading(let value) = $0 { value } else { nil } }
    #expect(fractions.first == 0); #expect(fractions.last == 1)
    #expect(zip(fractions, fractions.dropFirst()).allSatisfy { $0 <= $1 })
    #expect(Array(values.suffix(2)) == [.optimizing, .ready])
}

@Test(arguments: [InstallStep.download, .convert], [false, true])
func aFailedOrCancelledStepLeavesNoMarker(at step: InstallStep, cancelled: Bool) async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let fake = FakeInstaller(base: base), slot = ModelSlot()
    if cancelled { await fake.configure(gated: step) } else { await fake.configure(failing: [step]) }
    let engine = engine(base, fake, slot: slot)
    let installing = Task { try await engine.install(progress: { _ in }) }
    if cancelled {
        await eventually { await fake.waiting == step }
        installing.cancel()
        await #expect(throws: CancellationError.self) { try await installing.value }
    } else {
        await #expect(throws: TranscriberError.engine("\(step) failed")) { try await installing.value }
    }
    #expect(await engine.status() == .notInstalled)
    #expect(await fake.sawMarker == false)
    let left = try files(base)
    #expect(!left.contains(CohereInstalled.file))
    #expect(!left.contains { $0.hasSuffix(".download") || $0.contains("partial") })
    await expectFree(slot)
}

@Test func aChecksumMismatchFailsLeavesNoMarkerAndIsFetchedAgain() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let fake = FakeInstaller(base: base)
    await fake.configure(corrupt: "tokenizer.json")
    let engine = engine(base, fake)
    await #expect(throws: TranscriberError.engine("tokenizer.json from test/cohere does not match its pinned sha256")) {
        try await engine.install(progress: { _ in })
    }
    #expect(await engine.status() == .notInstalled)
    #expect(try files(base) == ["config.json", "processor_config.json"])
    #expect(await fake.conversions.isEmpty)

    await fake.configure()
    try await engine.install(progress: { _ in })
    #expect(await engine.status() == .ready)
    #expect(await fake.downloads.suffix(2) == ["tokenizer.json", "model.safetensors"])
}

@Test func aRetryAfterAFailedConversionReusesTheCheckedDownloads() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let fake = FakeInstaller(base: base)
    await fake.configure(failing: [.convert])
    let engine = engine(base, fake)
    await #expect(throws: TranscriberError.self) { try await engine.install(progress: { _ in }) }
    await fake.configure()
    try await engine.install(progress: { _ in })
    #expect(await engine.status() == .ready)
    #expect(await fake.downloads.count == 4)
    #expect(await fake.conversions.count == 2)
}

// A marker over an incomplete model would read as not installed at once, and the checked checkpoint would be gone. The
// install fails instead and keeps it, so the retry converts it again without fetching it.
@Test(arguments: [ConversionMishap.removesTokenizer, .writesNothing])
func aConversionThatLeavesTheModelIncompleteFailsAndKeepsTheCheckpoint(_ mishap: ConversionMishap) async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let fake = FakeInstaller(base: base)
    await fake.configure(mishap: mishap)
    let engine = engine(base, fake)
    await #expect(throws: TranscriberError.self) { try await engine.install(progress: { _ in }) }
    #expect(await engine.status() == .notInstalled)
    let left = try files(base)
    #expect(!left.contains(CohereInstalled.file))
    #expect(left.contains(CohereSpec.originalWeights))

    await fake.configure()
    try await engine.install(progress: { _ in })
    #expect(await engine.status() == .ready)
    #expect(await fake.downloads.filter { $0 == "model.safetensors" }.count == 1)
    #expect(await fake.conversions.count == 2)
}

// A quit between the marker and the checkpoint's removal, or a removal that failed, leaves up to 4.29 GB. Reading the
// status deletes nothing. Installing the installed model removes it.
@Test func aCheckpointLeftNextToAnInstalledModelGoesOnInstall() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let fake = FakeInstaller(base: base), engine = engine(base, fake)
    try await engine.install(progress: { _ in })
    let original = base.appendingPathComponent("Cohere/nano").appendingPathComponent(CohereSpec.originalWeights)

    try contents["model.safetensors"]!.write(to: original)
    #expect(await engine.status() == .ready)
    #expect(FileManager.default.fileExists(atPath: original.path))

    try await engine.install(progress: { _ in })
    #expect(!FileManager.default.fileExists(atPath: original.path))
    #expect(await fake.conversions.count == 1)
}

// Converted weights cut short, as by an incomplete restore from a backup, next to a marker that names the model: the
// model is not installed, and installing it again replaces them.
@Test func convertedWeightsCutShortAreNotInstalledAndInstallAgain() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let engine = engine(base, FakeInstaller(base: base))
    try await engine.install(progress: { _ in })
    let weights = base.appendingPathComponent("Cohere/nano/model.safetensors")
    try Data("conv".utf8).write(to: weights)
    #expect(await engine.status() == .notInstalled)
    try await engine.install(progress: { _ in })
    #expect(await engine.status() == .ready)
    #expect(try Data(contentsOf: weights) == Data("converted".utf8))
}

// An earlier build wrote the marker without the install's checks, recording empty converted weights or a companion file
// changed after its check at the size it found. Such a model is not installed, and the checkpoint it left installs it
// again without fetching it.
@Test(arguments: [(CohereSpec.convertedWeights, Data()), ("tokenizer.json", Data("{}".utf8))])
func aMarkerOverAFileTheInstallRefusesKeepsTheCheckpoint(_ name: String, _ data: Data) async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let folder = base.appendingPathComponent("Cohere/nano")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    for file in spec.files { try contents[file.name]!.write(to: folder.appendingPathComponent(file.name)) }
    try Data("converted".utf8).write(to: folder.appendingPathComponent(CohereSpec.convertedWeights))
    try data.write(to: folder.appendingPathComponent(name))
    let original = folder.appendingPathComponent(CohereSpec.originalWeights)
    try contents["model.safetensors"]!.write(to: original)
    var sizes: [String: Int64] = [:]
    for file in CohereSpec.installedFiles {
        sizes[file] = Int64(try Data(contentsOf: folder.appendingPathComponent(file)).count)
    }
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    try encoder.encode(CohereInstalled(spec: spec, sizes: sizes, installedAt: Date()))
        .write(to: folder.appendingPathComponent(CohereInstalled.file))
    let fake = FakeInstaller(base: base), engine = engine(base, fake)

    #expect(await engine.status() == .notInstalled)
    #expect(FileManager.default.fileExists(atPath: original.path))
    try await engine.install(progress: { _ in })
    #expect(await engine.status() == .ready)
    #expect(await fake.downloads == (name == "tokenizer.json" ? ["tokenizer.json"] : []))
    #expect(await fake.conversions.count == 1)
    #expect(!FileManager.default.fileExists(atPath: original.path))
}

// Cancelling while a finished download is checked leaves it whole on disk. A retry checks it instead of fetching the
// checkpoint again, and still fetches one that does not match.
@Test func aRetryChecksADownloadLeftBehindInsteadOfFetchingItAgain() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let folder = base.appendingPathComponent("Cohere/nano")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    try contents["model.safetensors"]!.write(to: folder.appendingPathComponent(CohereSpec.originalWeights + ".download"))
    var corrupt = contents["tokenizer.json"]!
    corrupt[0] ^= 0xff
    try corrupt.write(to: folder.appendingPathComponent("tokenizer.json.download"))
    let fake = FakeInstaller(base: base)
    let engine = engine(base, fake)
    try await engine.install(progress: { _ in })
    #expect(await engine.status() == .ready)
    #expect(await fake.downloads == ["config.json", "processor_config.json", "tokenizer.json"])
    #expect(await fake.conversions.count == 1)
}

@Test func cohereInstallConvertsOnlyWhileHoldingTheSlot() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let fake = FakeInstaller(base: base), slot = ModelSlot(), statuses = Statuses()
    let engine = engine(base, fake, slot: slot)
    try await slot.acquire()
    let installing = Task { try await engine.install(progress: statuses.append) }
    await eventually { await slot.waiting == 1 }
    #expect(statuses.values.last == .optimizing)
    #expect(await fake.conversions.isEmpty)
    await slot.release()
    try await installing.value
    #expect(await fake.conversions.count == 1)
    await expectFree(slot)
}

@Test func concurrentCohereInstallsShareOneDownload() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let fake = FakeInstaller(base: base)
    await fake.configure(gated: .download)
    let engine = engine(base, fake)
    let first = Task { try await engine.install(progress: { _ in }) }
    await eventually { await fake.waiting == .download }
    let second = Task { try await engine.install(progress: { _ in }) }
    await fake.open()
    try await first.value; try await second.value
    #expect(await fake.downloads.count == 4)
    #expect(await fake.conversions.count == 1)
}

@Test func aCohereInstallLeavesTheWhisperInstallAsItWas() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let whisperFolder = base.appendingPathComponent("whisper"), tokenizer = base.appendingPathComponent("tokenizer")
    for (folder, entries) in [(whisperFolder, ModelSpec.requiredEntries), (tokenizer, ModelSpec.tokenizerEntries)] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for entry in entries {
            let url = folder.appendingPathComponent(entry)
            if entry.hasSuffix(".mlmodelc") { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
            else { try Data("{}".utf8).write(to: url) }
        }
    }
    let encoder = JSONEncoder(); encoder.dateEncodingStrategy = .iso8601
    let variant = "openai_whisper-tiny"
    try encoder.encode(WhisperKitEngine.InstalledModel(variant: variant, folder: "whisper", tokenizerFolder: "tokenizer",
                                                       installedAt: Date(timeIntervalSince1970: 1_000)))
        .write(to: base.appendingPathComponent(ModelSpec.installMarker))
    let whisper = LiveWhisper.engine(base: base, slot: ModelSlot(), variant: variant)
    let before = try Data(contentsOf: base.appendingPathComponent(ModelSpec.installMarker))
    #expect(await whisper.status() == .ready)

    let fake = FakeInstaller(base: base)
    await fake.configure(failing: [.convert])
    let cohere = engine(base, fake)
    await #expect(throws: TranscriberError.self) { try await cohere.install(progress: { _ in }) }
    await fake.configure()
    try await cohere.install(progress: { _ in })

    #expect(await cohere.status() == .ready)
    #expect(await whisper.status() == .ready)
    #expect(try Data(contentsOf: base.appendingPathComponent(ModelSpec.installMarker)) == before)
}

@Test func removalDeletesOnlyThisModelsFolder() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let slot = ModelSlot(), engine = engine(base, FakeInstaller(base: base), slot: slot)
    try await engine.install(progress: { _ in })
    let others = [base.appendingPathComponent("Cohere/2b/installed.json"), base.appendingPathComponent("installed.json"),
                  base.appendingPathComponent("models/whisper/AudioEncoder.mlmodelc")]
    for url in others {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("keep".utf8).write(to: url)
    }

    try await engine.remove(check: {})
    #expect(await engine.status() == .notInstalled)
    #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("Cohere/nano").path))
    for url in others { #expect(FileManager.default.fileExists(atPath: url.path)) }
    await expectFree(slot)

    try await engine.remove(check: {})
    try await engine.install(progress: { _ in })
    #expect(await engine.status() == .ready)
}

// Also what an install left behind that never became a model.
@Test func removalClearsDownloadsOfAnInstallThatDidNotFinish() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let fake = FakeInstaller(base: base)
    await fake.configure(failing: [.convert])
    let engine = engine(base, fake)
    await #expect(throws: TranscriberError.self) { try await engine.install(progress: { _ in }) }
    #expect(try !files(base).isEmpty)
    #expect(await engine.hasFiles())
    try await engine.remove(check: {})
    #expect(!FileManager.default.fileExists(atPath: base.appendingPathComponent("Cohere/nano").path))
    #expect(await !engine.hasFiles())
}

// A loaded model holds the slot, and may still be reading these files. The removal asks again once it holds the slot.
@Test func removalWaitsForTheSlot() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let slot = ModelSlot(), engine = engine(base, FakeInstaller(base: base), slot: slot)
    try await engine.install(progress: { _ in })
    try await slot.acquire()
    let asked = Counter()
    let removing = Task { try await engine.remove(check: { asked.add() }) }
    await eventually { await slot.waiting == 1 }
    #expect(await engine.status() == .ready)
    #expect(asked.value == 0)
    await slot.release()
    try await removing.value
    #expect(asked.value == 1)
    #expect(await engine.status() == .notInstalled)
    await expectFree(slot)
}

@Test func removalCalledOffByItsCheckKeepsTheModel() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let slot = ModelSlot(), engine = engine(base, FakeInstaller(base: base), slot: slot)
    try await engine.install(progress: { _ in })
    let before = try files(base)
    await #expect(throws: TranscriberError.cancelled) { try await engine.remove(check: { throw TranscriberError.cancelled }) }
    #expect(try files(base) == before)
    #expect(await engine.status() == .ready)
    await expectFree(slot)
}

@Test func removalIsRefusedWhileTheModelInstalls() async throws {
    let base = try modelBase(); defer { try? FileManager.default.removeItem(at: base) }
    let fake = FakeInstaller(base: base), slot = ModelSlot()
    await fake.configure(gated: .download)
    let engine = engine(base, fake, slot: slot)
    let installing = Task { try await engine.install(progress: { _ in }) }
    await eventually { await fake.waiting == .download }
    await #expect(throws: TranscriberError.modelInUse) { try await engine.remove(check: {}) }
    #expect(FileManager.default.fileExists(atPath: base.appendingPathComponent("Cohere/nano").path))
    await fake.open()
    try await installing.value
    #expect(await engine.status() == .ready)
    await expectFree(slot)
}

// A link the user made can put the model's folder, or the folder above it, on another volume. Deleting through the link
// would delete what it points at, outside `base`: also the checkpoint left next to the install it reaches.
@Test(arguments: ["Cohere", "Cohere/nano"])
func removalRefusesAFolderReachedThroughALink(_ linked: String) async throws {
    let root = try modelBase(); defer { try? FileManager.default.removeItem(at: root) }
    let base = root.appendingPathComponent("base"), outside = root.appendingPathComponent("outside")
    let installed = engine(outside, FakeInstaller(base: outside))
    try await installed.install(progress: { _ in })
    try contents["model.safetensors"]!.write(to: outside.appendingPathComponent("Cohere/nano/\(CohereSpec.originalWeights)"))
    let link = base.appendingPathComponent(linked)
    try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside.appendingPathComponent(linked))
    let before = try files(outside)
    let slot = ModelSlot(), engine = engine(base, FakeInstaller(base: base), slot: slot)
    #expect(await engine.status() == .ready)

    await #expect(throws: TranscriberError.self) { try await engine.remove(check: {}) }
    #expect(await engine.status() == .ready)
    try await engine.install(progress: { _ in })
    #expect(try files(outside) == before)
    #expect(await installed.status() == .ready)
    await expectFree(slot)
}

// An install deletes and writes in the model's folder as a removal does, so a link there would send both to what it
// points at: here an install that is not whole, whose marker and wrong file the install would delete and replace.
@Test(arguments: ["Cohere", "Cohere/nano"])
func installRefusesAFolderReachedThroughALink(_ linked: String) async throws {
    let root = try modelBase(); defer { try? FileManager.default.removeItem(at: root) }
    let base = root.appendingPathComponent("base"), outside = root.appendingPathComponent("outside")
    try await engine(outside, FakeInstaller(base: outside)).install(progress: { _ in })
    let target = outside.appendingPathComponent("Cohere/nano")
    try Data("changed".utf8).write(to: target.appendingPathComponent("config.json"))
    let link = base.appendingPathComponent(linked)
    try FileManager.default.createDirectory(at: link.deletingLastPathComponent(), withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside.appendingPathComponent(linked))
    func snapshot() throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: FileManager.default.contentsOfDirectory(atPath: target.path)
            .map { ($0, try Data(contentsOf: target.appendingPathComponent($0))) })
    }
    let before = try snapshot()
    let fake = FakeInstaller(base: base), slot = ModelSlot(), engine = engine(base, fake, slot: slot)
    #expect(await engine.status() == .notInstalled)

    await #expect(throws: TranscriberError.self) { try await engine.install(progress: { _ in }) }
    #expect(try snapshot() == before)
    #expect(await fake.downloads.isEmpty)
    #expect(await engine.status() == .notInstalled)
    await expectFree(slot)
}
