import Foundation
import RecorderCore
import WhisperKit

enum WhisperPrompt {
    /// Whole terms from the last (most important) back, joined by "、" with a leading space as WhisperKit's CLI encodes a
    /// prompt, while the prompt stays at or under `limit` tokens, special tokens dropped and not counted. WhisperKit keeps
    /// at most (maxTokenContext / 2) - 1 = 111 tokens from the end, so the limit never lets it cut a term in half or drop
    /// the last. The prompt also counts against the 223 tokens one window may decode, and a window that runs out before a
    /// timestamp skips the rest of its audio: 60 leaves about 160 for dense speech. nil when `terms` is empty or not even
    /// the last fits.
    static func tokens(terms: [String], limit: Int = 60, encode: (String) -> [Int], specialBegin: Int) -> [Int]? {
        var kept: [String] = [], tokens: [Int]?
        for term in terms.reversed() {
            let encoded = encode(" " + ([term] + kept).joined(separator: "、")).filter { $0 < specialBegin }
            guard encoded.count <= limit else { break }
            kept.insert(term, at: 0)
            tokens = encoded
        }
        return tokens
    }
}

/// Internal boundary for testing session ownership without loading Core ML. No SDK types cross it.
protocol WhisperSession: Sendable {
    /// `hint`: terms for the decoder prompt, the most important last.
    func transcribe(_ url: URL, language: String, hint: [String]) async throws -> [EngineSegmentDTO]
    func fractionCompleted() async -> Double
    func unload() async
}

actor LiveWhisperSession: WhisperSession {
    private let kit: WhisperKit

    init(folder: URL, tokenizerFolder: URL) async throws {
        let kit = try await OfflineWhisperKit(WhisperKitConfig(
            modelFolder: folder.path, tokenizerFolder: tokenizerFolder,
            verbose: false, prewarm: false, load: false, download: false))
        do {
            try await kit.loadModels()
            try Task.checkCancellation()
        } catch {
            await kit.unloadModels()
            throw error
        }
        self.kit = kit
    }

    func transcribe(_ url: URL, language: String, hint: [String]) async throws -> [EngineSegmentDTO] {
        var options = DecodingOptions()
        options.language = language
        options.detectLanguage = false
        options.skipSpecialTokens = true
        options.chunkingStrategy = .vad
        if let tokenizer = kit.tokenizer,
           let prompt = WhisperPrompt.tokens(terms: hint, encode: { tokenizer.encode(text: $0) },
                                             specialBegin: tokenizer.specialTokens.specialTokenBegin) {
            options.promptTokens = prompt
            options.usePrefillPrompt = true
        }
        // Stream the file rather than allocating one 16 kHz buffer for a long interview.
        let results = try await kit.transcribe(audioPath: url.path,
            audioInputOptions: AudioInputOptions(audioLoadingMode: .incremental), decodeOptions: options)
        // Interpretation belongs to EngineOutput.normalize in Core.
        return results.flatMap(\.segments).map {
            EngineSegmentDTO(start: $0.start, end: $0.end, text: $0.text,
                avgLogprob: $0.avgLogprob, noSpeechProb: $0.noSpeechProb, compressionRatio: $0.compressionRatio)
        }
    }

    func fractionCompleted() -> Double { kit.progress.fractionCompleted }
    func unload() async { await kit.unloadModels() }
}

/// Internal boundary of `WhisperKitLiveTranscriber`, so its lifecycle can be tested without Core ML.
protocol UtteranceSession: Sendable {
    func transcribe(samples: [Float], language: String) async throws -> [EngineSegmentDTO]
    func unload() async
}

/// Same model loading as `LiveWhisperSession`, decoding one utterance from memory.
actor WhisperKitUtteranceSession: UtteranceSession {
    private let kit: WhisperKit

    init(folder: URL, tokenizerFolder: URL) async throws {
        let kit = try await OfflineWhisperKit(WhisperKitConfig(
            modelFolder: folder.path, tokenizerFolder: tokenizerFolder,
            verbose: false, prewarm: false, load: false, download: false))
        do {
            try await kit.loadModels()
            try Task.checkCancellation()
        } catch {
            await kit.unloadModels()
            throw error
        }
        self.kit = kit
    }

    func transcribe(samples: [Float], language: String) async throws -> [EngineSegmentDTO] {
        var options = DecodingOptions()
        options.language = language
        options.detectLanguage = false
        options.skipSpecialTokens = true
        // No chunking: the caller sends one utterance, or recent lines joined, within Whisper's 30 s window.
        let results = try await kit.transcribe(audioArray: samples, decodeOptions: options)
        return results.flatMap(\.segments).map {
            EngineSegmentDTO(start: $0.start, end: $0.end, text: $0.text,
                avgLogprob: $0.avgLogprob, noSpeechProb: $0.noSpeechProb, compressionRatio: $0.compressionRatio)
        }
    }

    func unload() async { await kit.unloadModels() }
}
