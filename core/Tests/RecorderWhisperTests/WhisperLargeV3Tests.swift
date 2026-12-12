import Foundation
import RecorderCore
import Testing
@testable import RecorderWhisper

// large-v3 and large-v3-turbo are two models of one `Models` base. They share the tokenizer and WhisperKit's repo folder, and
// each has its own marker, so what one install or removal does must never change what the other reads as installed.

private let turboVariant = "openai_whisper-tiny"
private let largeV3Variant = "openai_whisper-large-v3"
private let repo = "models/argmaxinc/whisperkit-coreml"
private let tokenizerPath = "models/openai/whisper-large-v3"

private struct Rig {
    let base: URL
    let turboFolder: URL
    let largeV3Folder: URL
    let tokenizer: URL

    init() throws {
        base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        turboFolder = base.appendingPathComponent("\(repo)/\(turboVariant)")
        largeV3Folder = base.appendingPathComponent("\(repo)/\(largeV3Variant)")
        tokenizer = base.appendingPathComponent(tokenizerPath)
        try Self.write(turboFolder, entries: ModelSpec.requiredEntries)
        try Self.write(largeV3Folder, entries: WhisperModelSpec.largeV3.requiredEntries)
        try Self.write(tokenizer, entries: ModelSpec.tokenizerEntries)
    }

    func remove() { try? FileManager.default.removeItem(at: base) }

    /// What WhisperKit's download leaves, so the engines only validate it and write a marker.
    private static func write(_ folder: URL, entries: [String]) throws {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for entry in entries {
            let url = folder.appendingPathComponent(entry)
            if entry.hasSuffix(".mlmodelc") { try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true) }
            else { try Data("{}".utf8).write(to: url) }
        }
    }

    func turbo() -> WhisperKitEngine {
        WhisperKitEngine(base: base, model: .turbo(variant: turboVariant), slot: ModelSlot(),
                         download: { _, _, _ in turboFolder }, prewarm: { _, _ in tokenizer })
    }

    func largeV3() -> WhisperKitEngine {
        WhisperKitEngine(base: base, model: .largeV3, slot: ModelSlot(), download: { selected, _, _ in
            #expect(selected == largeV3Variant)
            return largeV3Folder
        }, prewarm: { _, _ in tokenizer })
    }

    func marker(_ name: String) -> URL { base.appendingPathComponent(name) }
    func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }
}

@Test func installingLargeV3LeavesTurboInstalledAndWritesItsOwnMarker() async throws {
    let rig = try Rig(); defer { rig.remove() }
    let turbo = rig.turbo(), largeV3 = rig.largeV3()
    try await turbo.install { _ in }
    let turboMarker = try Data(contentsOf: rig.marker(ModelSpec.installMarker))
    #expect(await largeV3.status() == .notInstalled)

    try await largeV3.install { _ in }
    #expect(await largeV3.status() == .ready)
    #expect(await turbo.status() == .ready)
    #expect(try Data(contentsOf: rig.marker(ModelSpec.installMarker)) == turboMarker)
    #expect(rig.exists(rig.marker("installed-large-v3.json")))
    #expect(!rig.exists(rig.largeV3Folder.appendingPathComponent("TextDecoderContextPrefill.mlmodelc")))
}

@Test func installingTurboLeavesLargeV3Installed() async throws {
    let rig = try Rig(); defer { rig.remove() }
    try await rig.largeV3().install { _ in }
    let marker = try Data(contentsOf: rig.marker("installed-large-v3.json"))

    try await rig.turbo().install { _ in }
    #expect(await rig.largeV3().status() == .ready)
    #expect(await rig.turbo().status() == .ready)
    #expect(try Data(contentsOf: rig.marker("installed-large-v3.json")) == marker)
}

// The tokenizer is shared by every Whisper model, so a removal keeps it.
@Test func removingLargeV3KeepsTurboAndTheTokenizer() async throws {
    let rig = try Rig(); defer { rig.remove() }
    let turbo = rig.turbo(), largeV3 = rig.largeV3()
    try await turbo.install { _ in }
    try await largeV3.install { _ in }
    let turboMarker = try Data(contentsOf: rig.marker(ModelSpec.installMarker))

    try await largeV3.remove(check: {})
    #expect(await largeV3.status() == .notInstalled)
    #expect(await largeV3.hasFiles() == false)
    #expect(!rig.exists(rig.marker("installed-large-v3.json")))
    #expect(!rig.exists(rig.largeV3Folder))
    #expect(await turbo.status() == .ready)
    #expect(try Data(contentsOf: rig.marker(ModelSpec.installMarker)) == turboMarker)
    #expect(rig.exists(rig.turboFolder))
    #expect(rig.exists(rig.tokenizer))
}

@Test func removingTurboKeepsLargeV3() async throws {
    let rig = try Rig(); defer { rig.remove() }
    let turbo = rig.turbo(), largeV3 = rig.largeV3()
    try await turbo.install { _ in }
    try await largeV3.install { _ in }

    try await turbo.remove(check: {})
    #expect(await turbo.status() == .notInstalled)
    #expect(await largeV3.status() == .ready)
    #expect(rig.exists(rig.marker("installed-large-v3.json")))
    #expect(rig.exists(rig.largeV3Folder))
    #expect(rig.exists(rig.tokenizer))
}

// Without the marker a model is not installed, whatever its folder holds, and removing it still clears the folder.
@Test func largeV3FilesWithoutItsMarkerAreNotInstalledButAreRemovable() async throws {
    let rig = try Rig(); defer { rig.remove() }
    let largeV3 = rig.largeV3()
    #expect(await largeV3.status() == .notInstalled)
    #expect(await largeV3.hasFiles())

    try await largeV3.remove(check: {})
    #expect(!rig.exists(rig.largeV3Folder))
    #expect(rig.exists(rig.turboFolder))
}

@Test func largeV3IsRecordedInTheTranscriptsProvenanceByItsVariant() {
    let engine = WhisperKitEngine(base: URL(fileURLWithPath: "/nonexistent"), model: .largeV3, slot: ModelSlot())
    let identity = engine.identity(language: "ja")
    #expect(identity.engine == "whisperkit")
    #expect(identity.model == largeV3Variant)
    #expect(identity.chunking == "vad")
    #expect(engine.size.downloadBytes > ModelSpec.size.downloadBytes)
}
