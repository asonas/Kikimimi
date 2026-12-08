import Darwin
import Foundation
import RecorderCore
import Testing
import WhisperKit
@testable import RecorderWhisper

// Measures what live transcription costs on this Mac with the model the app uses. Explicit opt-in: it loads the
// installed large-v3-turbo (never downloads) and prints the numbers; it asserts only that each utterance produced text.
//   IR_INTEGRATION=1 mise run test --filter LiveLatencyTests
// IR_LIVE_VARIANT overrides the variant, to compare a smaller installed model.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["IR_INTEGRATION"] == "1"))
struct LiveLatencyTests {
    @Test func utteranceLengthsDecodeTimes() async throws {
        let base = ProcessInfo.processInfo.environment["IR_MODEL_BASE"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Kikimimi/Models")
        let variant = ProcessInfo.processInfo.environment["IR_LIVE_VARIANT"] ?? ModelSpec.defaultVariant
        let engine = LiveWhisper.engine(base: base, slot: ModelSlot(), variant: variant)
        guard await engine.status() == .ready else { throw TranscriberError.modelNotInstalled }
        let live = LiveWhisper.liveTranscriber(engine: engine)

        let url = try #require(Bundle.module.url(forResource: "kyoko-80s", withExtension: "m4a", subdirectory: "Fixtures"))
        let audio = try AudioProcessor.loadAudioAsFloatArray(fromPath: url.path)
        let rate = WhisperKit.sampleRate
        report("variant=\(variant) audio=\(String(format: "%.1f", Double(audio.count) / Double(rate)))s rss=\(residentMB())MB")

        let clock = ContinuousClock()
        let loadTime = try await clock.measure { try await live.load() }
        report("load=\(seconds(loadTime))s rss=\(residentMB())MB")

        for length in [2, 5, 10] {
            for run in 1...3 {
                let start = (run * 7 * rate) % max(1, audio.count - length * rate)
                let slice = Array(audio[start..<(start + length * rate)])
                var text = ""
                let elapsed = try await clock.measure {
                    text = try await live.transcribe(slice, language: "ja").map(\.text).joined()
                }
                let ratio = seconds(elapsed) / Double(length)
                report("utterance=\(length)s run=\(run) decode=\(String(format: "%.2f", seconds(elapsed)))s "
                    + "ratio=\(String(format: "%.2f", ratio)) rss=\(residentMB())MB chars=\(text.count)")
                #expect(!text.isEmpty)
            }
        }
        await live.unload()
        report("after unload rss=\(residentMB())MB")
    }

    private func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private func report(_ line: String) { FileHandle.standardError.write(Data("LIVE \(line)\n".utf8)) }

    private func residentMB() -> Int {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size / MemoryLayout<natural_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return result == KERN_SUCCESS ? Int(info.resident_size / 1_048_576) : -1
    }
}
