import Foundation
import MLX
import RecorderCore
import Testing
@testable import RecorderCohere

// Downloads Cohere's checkpoint at the pinned revision and converts it, as the app does.
//   IR_INTEGRATION=1 mise run test --filter CohereInstallIntegrationTests
// IR_COHERE_MODELS picks the models ("nano", "2b" or "nano,2b"; Nano when unset). IR_MODEL_BASE is the Models folder
// to install into, the app's own when unset. A model already installed there is not fetched again.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["IR_INTEGRATION"] == "1"))
struct CohereInstallIntegrationTests {
    @Test func installsThePinnedCheckpoint() async throws {
        let environment = ProcessInfo.processInfo.environment
        let base = environment["IR_MODEL_BASE"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Kikimimi/Models")
        let names = (environment["IR_COHERE_MODELS"] ?? "nano").split(separator: ",").map(String.init)
        for name in names {
            let spec = try #require([CohereSpec.nano, .twoB].first { $0.folder == name }, "No model named \(name)")
            let engine = CohereEngine(spec: spec, base: base, slot: ModelSlot())
            let folder = base.appendingPathComponent("Cohere/\(spec.folder)")
            let clock = ContinuousClock(), started = clock.now
            let converting = Counter()
            let downloaded = DurationBox()
            try await engine.install { status in
                if status == .optimizing, converting.value == 0 { converting.add(); downloaded.set(clock.now - started) }
            }
            let total = clock.now - started
            #expect(await engine.status() == .ready)
            let weights = folder.appendingPathComponent(CohereSpec.convertedWeights)
            let size = try weights.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            let (arrays, metadata) = try loadArraysAndMetadata(url: weights)
            #expect(metadata["format"] == "\(CohereInstalled.currentFormat)")
            #expect(!arrays.keys.contains { $0.hasPrefix("aux_ctc.") || $0.hasPrefix("preprocessor.") })
            let matrices = arrays.filter { $0.key.hasSuffix(".scales") }.count
            #expect(matrices > 0)
            #expect(arrays.filter { $0.value.dtype == .uint32 }.count == matrices)
            let footprint = footprintMB()
            report("\(spec.folder) install=\(seconds(total))s download+verify=\(downloaded.value.map { seconds($0) } ?? "-")s "
                + "weights=\(size) bytes tensors=\(arrays.count) quantized=\(matrices) "
                + "mlxPeak=\(Memory.peakMemory / 1_048_576)MB footprintPeak=\(footprint.peak)MB "
                + "folder=\(try folderSize(folder)) bytes")
        }
    }

    private func seconds(_ duration: Duration) -> String {
        String(format: "%.1f", Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18)
    }

    private func folderSize(_ folder: URL) throws -> Int {
        try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.fileSizeKey])
            .reduce(0) { $0 + ((try $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
    }
}

private final class DurationBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Duration?
    func set(_ value: Duration) { lock.withLock { stored = value } }
    var value: Duration? { lock.withLock { stored } }
}
