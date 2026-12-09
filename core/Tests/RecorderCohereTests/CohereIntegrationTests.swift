import AVFoundation
import Foundation
import MLX
import RecorderCore
import Testing
@testable import RecorderCohere

// Transcribes the Japanese reference clips that Cohere's repositories publish with their recorded outputs, and times
// 2-10 s slices of them. Needs the models installed (CohereInstallIntegrationTests).
//   IR_INTEGRATION=1 mise run test --filter CohereIntegrationTests
// IR_COHERE_MODELS picks the models ("nano,2b" when unset), IR_MODEL_BASE the Models folder (the app's when unset),
// IR_COHERE_DTYPE the activation type ("float16" or "float32"; the session's default when unset). Run one model per
// process for its own peak memory. The clips and samples.json are fetched at the pinned revision into the temporary
// folder, never into the repository.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["IR_INTEGRATION"] == "1"))
struct CohereIntegrationTests {
    struct Sample {
        let id: String
        let audio: [Float]
        let transcript: String
        let prompt: [Int]
    }

    @Test func transcribesTheJapaneseSamplesWithinTwoPercentCER() async throws {
        let environment = ProcessInfo.processInfo.environment
        let base = environment["IR_MODEL_BASE"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Kikimimi/Models")
        let dtype: DType? = switch environment["IR_COHERE_DTYPE"] { case "float32": .float32; case "float16": .float16; default: nil }
        for name in (environment["IR_COHERE_MODELS"] ?? "nano,2b").split(separator: ",").map(String.init) {
            let spec = try #require([CohereSpec.nano, .twoB].first { $0.folder == name }, "No model named \(name)")
            let engine = CohereEngine(spec: spec, base: base, slot: ModelSlot())
            let folder = try #require(await engine.installedFolder(), "\(name) is not installed under \(base.path)")
            let samples = try await Self.japaneseSamples(spec)

            let clock = ContinuousClock()
            var session: CohereMLXSession!
            let load = try clock.measure {
                session = if let dtype { try CohereMLXSession(folder: folder, dtype: dtype) } else { try CohereMLXSession(folder: folder) }
            }
            report("\(name) dtype=\(dtype.map { "\($0)" } ?? "default") load=\(format(load))s")
            for sample in samples {
                #expect(try await session.prompt(language: "ja") == sample.prompt)
                let started = clock.now
                let segments = try await session.transcribe(sample.audio, language: "ja")
                let elapsed = clock.now - started
                let text = segments.map(\.text).joined()
                let cer = Self.characterErrorRate(text, sample.transcript)
                report("\(name) \(sample.id) audio=\(String(format: "%.2f", Double(sample.audio.count) / 16_000))s "
                    + "time=\(format(elapsed))s cer=\(String(format: "%.4f", cer)) "
                    + "avgLogprob=\(segments.map { String(format: "%.3f", $0.avgLogprob) }) "
                    + "compressionRatio=\(segments.map { String(format: "%.2f", $0.compressionRatio) })"
                    + "\n  got:      \(text)\n  expected: \(sample.transcript)")
                #expect(cer <= 0.02, "\(name) \(sample.id): CER \(cer)")
                #expect(segments.allSatisfy { $0.compressionRatio < 2.4 && $0.noSpeechProb == 0 })
            }

            var slices: [[Float]] = []
            for sample in samples {
                for seconds in [2, 4, 6, 8, 10] where sample.audio.count >= seconds * 16_000 {
                    slices.append(Array(sample.audio.prefix(seconds * 16_000)))
                }
            }
            _ = try await session.transcribe(slices[0], language: "ja")
            var times: [(Int, Double)] = []
            for slice in slices {
                let started = clock.now
                _ = try await session.transcribe(slice, language: "ja")
                times.append((slice.count / 16_000, seconds(clock.now - started)))
            }
            let sorted = times.map(\.1).sorted()
            let footprint = footprintMB()
            report("\(name) utterances=\(times.map { "\($0.0)s:\(String(format: "%.3f", $0.1))" }.joined(separator: " ")) "
                + "median=\(String(format: "%.3f", sorted[sorted.count / 2]))s "
                + "mlxPeak=\(Memory.peakMemory / 1_048_576)MB footprint=\(footprint.now)MB footprintPeak=\(footprint.peak)MB")
            await session.unload()
        }
    }

    // The after-recording path with the real model: the long clip, silence until 32 s, the short clip. The first window is cut
    // at the silence 30 s in, so each window holds one whole clip and its segment lands at the window's place.
    @Test func afterRecordingCutsLongAudioAtItsQuietestPoint() async throws {
        let environment = ProcessInfo.processInfo.environment
        let base = environment["IR_MODEL_BASE"].map { URL(fileURLWithPath: $0) }
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/Kikimimi/Models")
        let name = (environment["IR_COHERE_MODELS"] ?? "nano").split(separator: ",").first.map(String.init) ?? "nano"
        let spec = try #require([CohereSpec.nano, .twoB].first { $0.folder == name })
        let samples = try await Self.japaneseSamples(spec).sorted { $0.audio.count > $1.audio.count }
        let long = samples[0], short = samples[1]
        let silence = 30 * 16_000 - long.audio.count + 2 * 16_000
        let track = long.audio + [Float](repeating: 0, count: silence) + short.audio

        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".caf")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(track.count)))
        buffer.frameLength = AVAudioFrameCount(track.count)
        track.withUnsafeBufferPointer { buffer.floatChannelData![0].update(from: $0.baseAddress!, count: track.count) }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)

        let engine = CohereEngine(spec: spec, base: base, slot: ModelSlot())
        let result = try await engine.transcribe(.init(audio: .init(remote: url), language: "ja"), progress: { _, _ in })
        let segments = try #require(result[.remote])
        report("\(name) after-recording track=\(track.count / 16_000)s segments="
            + segments.map { "[\(String(format: "%.2f", $0.start))-\(String(format: "%.2f", $0.end))] \($0.text)" }.joined(separator: " "))
        #expect(segments.count == 2)
        #expect(segments.first?.start == 0)
        #expect(segments.last?.start == 30)
        #expect(Self.characterErrorRate(segments.map(\.text).joined(), long.transcript + short.transcript) <= 0.02)
    }

    private func seconds(_ duration: Duration) -> Double {
        Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
    }

    private func format(_ duration: Duration) -> String { String(format: "%.3f", seconds(duration)) }

    /// Character-level Levenshtein distance over the expected text's length, without any normalization.
    static func characterErrorRate(_ actual: String, _ expected: String) -> Double {
        let a = Array(actual), b = Array(expected)
        guard !b.isEmpty else { return a.isEmpty ? 0 : 1 }
        var row = Array(0...b.count)
        for (i, x) in a.enumerated() {
            var next = [i + 1] + [Int](repeating: 0, count: b.count)
            for (j, y) in b.enumerated() { next[j + 1] = min(row[j + 1] + 1, next[j] + 1, row[j] + (x == y ? 0 : 1)) }
            row = next
        }
        return Double(row[b.count]) / Double(b.count)
    }

    private struct SamplesFile: Decodable {
        let samples: [Entry]
        struct Entry: Decodable {
            let sampleId: String, audio: String, audioSha256: String, language: String
            let outputs: Outputs
        }
        struct Outputs: Decodable { let clean: Output }
        struct Output: Decodable { let transcript: String, decoderPromptIds: [Int] }
    }

    /// The repository's Japanese samples at the pinned revision, each clip checked against its recorded sha256.
    static func japaneseSamples(_ spec: CohereSpec) async throws -> [Sample] {
        let cache = FileManager.default.temporaryDirectory.appendingPathComponent("kikimimi-cohere-samples/\(spec.folder)")
        try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
        func fetch(_ path: String) async throws -> URL {
            let local = cache.appendingPathComponent((path as NSString).lastPathComponent)
            if !FileManager.default.fileExists(atPath: local.path) {
                let url = URL(string: "https://huggingface.co/\(spec.repository)/resolve/\(spec.revision)/\(path)")!
                let (data, response) = try await URLSession.shared.data(from: url)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw TranscriberError.engine("Fetching \(path) failed") }
                try data.write(to: local)
            }
            return local
        }
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let file = try decoder.decode(SamplesFile.self, from: Data(contentsOf: try await fetch("tests/samples.json")))
        var samples: [Sample] = []
        for entry in file.samples where entry.language == "ja" {
            let url = try await fetch("tests/\(entry.audio)")
            let pinned = CohereFile(name: entry.audio, size: Int64((try url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0),
                                    sha256: entry.audioSha256)
            #expect(try pinned.matches(url), "\(entry.audio) does not match its recorded sha256")
            let source = try MonoAudioFile(url: url)
            var audio: [Float] = []
            while true { let block = try source.read(160_000); if block.isEmpty { break }; audio += block }
            samples.append(Sample(id: entry.sampleId, audio: audio, transcript: entry.outputs.clean.transcript,
                                  prompt: entry.outputs.clean.decoderPromptIds))
        }
        #expect(samples.count == 2)
        return samples
    }
}
