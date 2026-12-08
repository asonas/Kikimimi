import Compression
import Foundation
import MLX
import RecorderCore

/// One loaded model: features, greedy decoding in the clean transcript mode, and the port's segment values.
actor CohereMLXSession: CohereSession {
    /// MLX keeps freed buffers for reuse up to this many bytes. Process-wide: set before a session's MLX work and before
    /// a conversion's.
    static let cacheLimit = 256 << 20
    /// The reference generation config's `max_length`, prompt included.
    static let maxTokens = 512
    static let transcriptMode = "clean"

    private var model: CohereModel?
    private let features: CohereFeatures
    private let tokenizer: CohereTokenizer
    private let template: [String]
    private let languages: Set<String>

    private struct Processor: Decodable {
        let promptTemplate: [String]
        let promptSlots: Slots
        struct Slots: Decodable { let language: Values }
        struct Values: Decodable { let values: [String] }
    }

    /// float32 by default: with float16 activations the 2B model dropped a comma from a reference clip, for 7% less
    /// time and 0.5 GB less memory.
    init(folder: URL, dtype: DType = .float32) throws {
        Memory.cacheLimit = Self.cacheLimit
        let processor = folder.appendingPathComponent("processor_config.json")
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let prompt = try decoder.decode(Processor.self, from: Data(contentsOf: processor))
        template = prompt.promptTemplate; languages = Set(prompt.promptSlots.language.values)
        features = try CohereFeatures(processorConfig: processor)
        tokenizer = try CohereTokenizer(url: folder.appendingPathComponent("tokenizer.json"))
        model = try CohereModel(folder: folder, dtype: dtype)
    }

    func prompt(language: String) throws -> [Int] {
        guard languages.contains(language),
              let ids = tokenizer.prompt(template, slots: ["transcript_mode": Self.transcriptMode, "language": language])
        else { throw TranscriberError.engine("Cohere Transcribe 2 does not transcribe the language \(language)") }
        return ids
    }

    func transcribe(_ samples: [Float], language: String) async throws -> [EngineSegmentDTO] {
        guard let model else { throw TranscriberError.modelNotInstalled }
        let prompt = try prompt(language: language)
        guard let (frames, values) = features.logMel(samples) else { return [] }
        let memory = try model.encode(MLXArray(values, [frames, features.mels]))
        var cache = try model.cache(for: memory)
        var input = prompt, emitted: [Int] = [], logprobs: [Float] = []
        while prompt.count + emitted.count < Self.maxTokens {
            try Task.checkCancellation()
            let scores = try model.step(input, &cache)
            let token = Int(scores.argMax().item(UInt32.self))
            logprobs.append(scores[token].item(Float.self))
            if token == model.config.decoderConfig.eosTokenId { break }
            emitted.append(token)
            input = [token]
        }
        let text = tokenizer.decode(emitted)
        guard !text.isEmpty else { return [] }
        return [EngineSegmentDTO(start: 0, end: Float(samples.count) / Float(features.sampleRate), text: text,
                                 avgLogprob: logprobs.reduce(0, +) / Float(max(1, logprobs.count)), noSpeechProb: 0,
                                 compressionRatio: Self.compressionRatio(text))]
    }

    func unload() {
        model = nil
        Memory.clearCache()
    }

    /// Whisper's repetition measure: UTF-8 bytes over zlib-compressed bytes.
    static func compressionRatio(_ text: String) -> Float {
        let bytes = Array(text.utf8)
        guard !bytes.isEmpty else { return 0 }
        var output = [UInt8](repeating: 0, count: bytes.count + 64)
        let deflated = compression_encode_buffer(&output, output.count, bytes, bytes.count, nil, COMPRESSION_ZLIB)
        // COMPRESSION_ZLIB is raw deflate: zlib's stream adds a 2-byte header and a 4-byte checksum.
        return deflated > 0 ? Float(bytes.count) / Float(deflated + 6) : 0
    }
}
