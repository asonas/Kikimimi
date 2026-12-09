import Foundation
import MLX

/// Cohere's bf16 checkpoint to the weights the session reads (`CohereInstalled.currentFormat` 1). Names stay Cohere's.
///
/// - Every matrix, kernel-1 convolutions included, becomes 8-bit affine with groups of 64: `<name>.weight` holds the
///   packed values, `<name>.scales` and `<name>.biases` sit next to it. The token embedding stays bf16: it also makes
///   the logits, and it is small.
/// - Other convolution kernels move from PyTorch's channels-first layout to MLX's channels-last one, here and nowhere
///   else.
/// - Everything else stays bf16. The word-timing head (`aux_ctc`), the reference feature extractor's tensors and
///   BatchNorm's batch counters are dropped: transcription does not read them.
enum CohereConversion {
    static let bits = 8
    static let groupSize = 64

    /// One tensor at a time, so the checkpoint is never in memory whole.
    static func convert(_ source: URL, to destination: URL) throws {
        Memory.cacheLimit = CohereMLXSession.cacheLimit
        // Once `convertTensors` has returned, its arrays are freed, so this empties what they held. Also on throw: the
        // slot goes to the next model either way.
        defer { Memory.clearCache() }
        // Without a handler in scope, MLX ends the process on an error, such as a Metal buffer it cannot allocate.
        try withError { error in try convertTensors(source, to: destination, error) }
    }

    private static func convertTensors(_ source: URL, to destination: URL, _ error: ErrorBox) throws {
        var original = try loadArrays(url: source)
        var converted: [String: MLXArray] = [:]
        for name in original.keys.sorted() {
            try Task.checkCancellation()
            guard let tensor = original.removeValue(forKey: name), keeps(name) else { continue }
            let arrays = self.converted(name, tensor)
            eval(Array(arrays.values))
            try error.check()
            converted.merge(arrays) { _, new in new }
        }
        try Task.checkCancellation()
        try save(arrays: converted, metadata: ["format": "\(CohereInstalled.currentFormat)",
                                               "quantization": "affine bits=\(bits) group_size=\(groupSize)"], url: destination)
    }

    static func keeps(_ name: String) -> Bool {
        !name.hasPrefix("aux_ctc.") && !name.hasPrefix("preprocessor.") && !name.hasSuffix(".num_batches_tracked")
    }

    static func converted(_ name: String, _ tensor: MLXArray) -> [String: MLXArray] {
        var tensor = tensor
        if name.hasSuffix(".weight") && tensor.ndim == 3 && tensor.dim(2) == 1 {
            tensor = tensor.reshaped(tensor.dim(0), tensor.dim(1))
        }
        switch tensor.ndim {
        case 2 where name.hasSuffix(".weight") && !name.hasSuffix("token_embedding.weight") && tensor.dim(1) % groupSize == 0:
            let (packed, scales, biases) = quantized(tensor, groupSize: groupSize, bits: bits)
            let stem = name.dropLast(".weight".count)
            var arrays = [name: packed, "\(stem).scales": scales]
            if let biases { arrays["\(stem).biases"] = biases }
            return arrays
        case 3 where name.hasSuffix(".weight"): return [name: tensor.transposed(0, 2, 1)]
        case 4 where name.hasSuffix(".weight"): return [name: tensor.transposed(0, 2, 3, 1)]
        default: return [name: tensor]
        }
    }
}
