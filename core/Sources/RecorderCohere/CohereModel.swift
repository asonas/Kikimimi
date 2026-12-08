import Foundation
import MLX

/// Cohere Transcribe 2 (`cohere_asr_v2`) on MLX, reading the converted weights by Cohere's names. Follows the reference
/// implementation in transformers: a Conformer encoder with RoPE and per-head QK RMSNorm, a projection to the decoder's
/// width, and a pre-norm Transformer decoder with grouped-query self-attention, cross-attention and tied logits.
///
/// MLX ends the process on an error, such as a Metal buffer it cannot allocate, unless a handler is in scope. Loading
/// and decoding run under `withError`, so they throw instead. An array that failed is empty, and MLX Swift traps on
/// reading its shape or a value, so decoding checks for an error before each such read of an array it computed. The
/// weights are read freely: loading evaluated them and checked.
///
/// Not Sendable: it lives inside one actor.
final class CohereModel {
    struct Config: Decodable {
        let encoderConfig: Encoder
        let decoderConfig: Decoder
        struct Encoder: Decodable {
            let hiddenSize: Int, numHiddenLayers: Int, numAttentionHeads: Int, convKernelSize: Int
            let rmsNormEps: Float, ropeParameters: Rope
        }
        struct Decoder: Decodable {
            let hiddenSize: Int, numHiddenLayers: Int, numAttentionHeads: Int, numKeyValueHeads: Int, headDim: Int
            let rmsNormEps: Float, ropeParameters: Rope, eosTokenId: Int
        }
        struct Rope: Decodable { let ropeTheta: Float }
    }

    let config: Config
    /// What activations are computed in. Weights not stored as 8-bit are cast to it once, at load.
    let dtype: DType
    private var weights: [String: MLXArray]

    init(folder: URL, dtype: DType) throws {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let config = try decoder.decode(Config.self, from: Data(contentsOf: folder.appendingPathComponent("config.json")))
        self.config = config
        self.dtype = dtype
        weights = try withError {
            var weights = try loadArrays(url: folder.appendingPathComponent(CohereSpec.convertedWeights))
            for (name, array) in weights where array.dtype != .uint32 && array.dtype != dtype { weights[name] = array.asType(dtype) }
            // Eval-mode BatchNorm as one multiply-add.
            for layer in 0..<config.encoderConfig.numHiddenLayers {
                let norm = "encoder.layers.\(layer).conv.batch_norm"
                guard let mean = weights.removeValue(forKey: "\(norm).running_mean"),
                      let variance = weights.removeValue(forKey: "\(norm).running_var"),
                      let gamma = weights.removeValue(forKey: "\(norm).weight"),
                      let beta = weights.removeValue(forKey: "\(norm).bias") else { throw CohereModelError.missing(norm) }
                let scale = gamma * rsqrt(variance.asType(.float32) + 1e-5).asType(dtype)
                weights["\(norm).scale"] = scale
                weights["\(norm).shift"] = beta - mean * scale
            }
            eval(Array(weights.values))
            return weights
        }
    }

    // MARK: Encoder

    /// `features`: 1 × frames × mels × 1, channels-last, as time is the height and mels the width of a one-channel image.
    /// Returns the encoder output projected to the decoder's width: 1 × frames/8 × hidden.
    private func encode(_ features: MLXArray, _ error: ErrorBox) throws -> MLXArray {
        let encoder = config.encoderConfig
        var x = features.asType(dtype)
        x = silu(try conv2d(x, "encoder.pre_encode.conv.0", stride: 2, padding: 1))
        for (depthwise, pointwise) in [(2, 3), (5, 6)] {
            x = try conv2d(x, "encoder.pre_encode.conv.\(depthwise)", stride: 2, padding: 1, depthwise: true)
            x = silu(try conv2d(x, "encoder.pre_encode.conv.\(pointwise)"))
        }
        // The reference flattens channels before mel bins.
        x = x.transposed(0, 1, 3, 2).flattened(start: 2)
        x = try linear(x, "encoder.pre_encode.out")

        let heads = encoder.numAttentionHeads, headDim = encoder.hiddenSize / heads
        for layer in 0..<encoder.numHiddenLayers {
            let prefix = "encoder.layers.\(layer)"
            x = x + 0.5 * (try feedForward(try norm(x, "\(prefix).norm_feed_forward1", encoder.rmsNormEps), "\(prefix).feed_forward1"))

            let h = try norm(x, "\(prefix).norm_self_att", encoder.rmsNormEps)
            let q = try headNorm(try linear(h, "\(prefix).self_attn.linear_q"), "\(prefix).self_attn.q_norm", heads, headDim,
                                 encoder.rmsNormEps)
            let k = try headNorm(try linear(h, "\(prefix).self_attn.linear_k"), "\(prefix).self_attn.k_norm", heads, headDim,
                                 encoder.rmsNormEps)
            let v = try linear(h, "\(prefix).self_attn.linear_v").reshaped(1, -1, heads, headDim).transposed(0, 2, 1, 3)
            let attention = MLXFast.scaledDotProductAttention(
                queries: rope(q, headDim, theta: encoder.ropeParameters.ropeTheta, offset: 0),
                keys: rope(k, headDim, theta: encoder.ropeParameters.ropeTheta, offset: 0), values: v,
                scale: 1 / Float(headDim).squareRoot(), mask: .none)
            x = x + (try linear(attention.transposed(0, 2, 1, 3).reshaped(1, -1, heads * headDim), "\(prefix).self_attn.linear_out"))

            x = x + (try convolution(try norm(x, "\(prefix).norm_conv", encoder.rmsNormEps), "\(prefix).conv", error))
            x = x + 0.5 * (try feedForward(try norm(x, "\(prefix).norm_feed_forward2", encoder.rmsNormEps), "\(prefix).feed_forward2"))
        }
        x = try norm(x, "encoder.final_norm", encoder.rmsNormEps)
        return try linear(x, "transf_decoder._decoder.encoder_bridge")
    }

    private func feedForward(_ x: MLXArray, _ prefix: String) throws -> MLXArray {
        try linear(silu(try linear(x, "\(prefix).gate_proj")) * (try linear(x, "\(prefix).up_proj")), "\(prefix).down_proj")
    }

    private func convolution(_ x: MLXArray, _ prefix: String, _ error: ErrorBox) throws -> MLXArray {
        let halves = split(try linear(x, "\(prefix).pointwise_conv1"), parts: 2, axis: -1)
        // A split that failed returns no halves.
        try error.check()
        var y = halves[0] * sigmoid(halves[1])
        let kernel = try weight("\(prefix).depthwise_conv.weight")
        y = conv1d(y, kernel, padding: (kernel.dim(1) - 1) / 2, groups: kernel.dim(0)) + (try weight("\(prefix).depthwise_conv.bias"))
        y = y * (try weight("\(prefix).batch_norm.scale")) + (try weight("\(prefix).batch_norm.shift"))
        return try linear(silu(y), "\(prefix).pointwise_conv2")
    }

    // MARK: Decoder

    /// Greedy decoding of `features`, row-major `frames` × `mels`, after `prompt`, up to `maxTokens` tokens with the
    /// prompt: the tokens emitted before end of text, and the log-probability of each token chosen, end of text included.
    func decode(_ features: [Float], frames: Int, mels: Int, prompt: [Int],
                maxTokens: Int) throws -> (tokens: [Int], logprobs: [Float]) {
        try withError { error in
            let spectrogram = MLXArray(features, [1, frames, mels, 1])
            try error.check()
            var cache = try self.cache(for: try encode(spectrogram, error))
            try error.check()
            var input = prompt, tokens: [Int] = [], logprobs: [Float] = []
            while prompt.count + tokens.count < maxTokens {
                try Task.checkCancellation()
                let scores = try step(input, &cache, error)
                // The best token's log-probability is the largest. Both are evaluated before the check, so reading them
                // computes nothing more that could fail.
                let best = scores.argMax(), logprob = scores.max()
                eval(best, logprob)
                try error.check()
                let token = Int(best.item(UInt32.self))
                logprobs.append(logprob.item(Float.self))
                if token == config.decoderConfig.eosTokenId { break }
                tokens.append(token)
                input = [token]
            }
            return (tokens, logprobs)
        }
    }

    /// Keys and values of every decoder layer: self-attention grows a token at a time, cross-attention is fixed.
    struct Cache {
        var selfKeys: [MLXArray?], selfValues: [MLXArray?]
        var crossKeys: [MLXArray], crossValues: [MLXArray]
        var length = 0
    }

    func cache(for memory: MLXArray) throws -> Cache {
        let decoder = config.decoderConfig
        var keys: [MLXArray] = [], values: [MLXArray] = []
        for layer in 0..<decoder.numHiddenLayers {
            let prefix = "transf_decoder._decoder.layers.\(layer).cross_attention"
            keys.append(try headNorm(try linear(memory, "\(prefix).k_proj"), "\(prefix).k_norm", decoder.numAttentionHeads,
                                     decoder.headDim, decoder.rmsNormEps))
            values.append(try linear(memory, "\(prefix).v_proj").reshaped(1, -1, decoder.numAttentionHeads, decoder.headDim)
                .transposed(0, 2, 1, 3))
        }
        let empty = [MLXArray?](repeating: nil, count: decoder.numHiddenLayers)
        return Cache(selfKeys: empty, selfValues: empty, crossKeys: keys, crossValues: values)
    }

    /// Log-probabilities of the next token after `tokens`, which follow the `cache.length` tokens already in `cache`.
    private func step(_ tokens: [Int], _ cache: inout Cache, _ error: ErrorBox) throws -> MLXArray {
        let decoder = config.decoderConfig
        let heads = decoder.numAttentionHeads, kvHeads = decoder.numKeyValueHeads, headDim = decoder.headDim
        let embedding = try weight("transf_decoder._decoder.embedding.token_embedding.weight")
        var x = embedding.take(MLXArray(tokens.map(Int32.init)), axis: 0).reshaped(1, tokens.count, decoder.hiddenSize)
        let theta = decoder.ropeParameters.ropeTheta, scale = 1 / Float(headDim).squareRoot()
        for layer in 0..<decoder.numHiddenLayers {
            let prefix = "transf_decoder._decoder.layers.\(layer)"
            var h = try norm(x, "\(prefix).self_norm", decoder.rmsNormEps)
            let q = rope(try headNorm(try linear(h, "\(prefix).self_attention.q_proj"), "\(prefix).self_attention.q_norm",
                                      heads, headDim, decoder.rmsNormEps), headDim, theta: theta, offset: cache.length)
            var k = rope(try headNorm(try linear(h, "\(prefix).self_attention.k_proj"), "\(prefix).self_attention.k_norm",
                                      kvHeads, headDim, decoder.rmsNormEps), headDim, theta: theta, offset: cache.length)
            var v = try linear(h, "\(prefix).self_attention.v_proj").reshaped(1, -1, kvHeads, headDim).transposed(0, 2, 1, 3)
            if let keys = cache.selfKeys[layer], let values = cache.selfValues[layer] {
                k = concatenated([keys, k], axis: 2); v = concatenated([values, v], axis: 2)
            }
            cache.selfKeys[layer] = k; cache.selfValues[layer] = v
            var attention = MLXFast.scaledDotProductAttention(queries: q, keys: k, values: v, scale: scale,
                                                              mask: tokens.count > 1 ? .causal : .none)
            x = x + (try linear(attention.transposed(0, 2, 1, 3).reshaped(1, -1, heads * headDim), "\(prefix).self_attention.o_proj"))

            h = try norm(x, "\(prefix).cross_norm", decoder.rmsNormEps)
            let crossQ = try headNorm(try linear(h, "\(prefix).cross_attention.q_proj"), "\(prefix).cross_attention.q_norm",
                                      heads, headDim, decoder.rmsNormEps)
            attention = MLXFast.scaledDotProductAttention(queries: crossQ, keys: cache.crossKeys[layer],
                                                          values: cache.crossValues[layer], scale: scale, mask: .none)
            x = x + (try linear(attention.transposed(0, 2, 1, 3).reshaped(1, -1, heads * headDim), "\(prefix).cross_attention.o_proj"))

            h = try norm(x, "\(prefix).ffn_norm", decoder.rmsNormEps)
            x = x + (try feedForward(h, "\(prefix).ffn"))
        }
        cache.length += tokens.count
        // Not a subscript: one reads the shape of `x` and of its result, either of which may have failed.
        let last = try norm(x.take(MLXArray(Int32(tokens.count - 1)), axis: 1), "transf_decoder._decoder.final_norm",
                            decoder.rmsNormEps)
        let logits = matmul(last, embedding.T).asType(.float32)
        return logits - logits.logSumExp(axis: -1, keepDims: true)
    }

    // MARK: Pieces

    private func weight(_ name: String) throws -> MLXArray {
        guard let array = weights[name] else { throw CohereModelError.missing(name) }
        return array
    }

    /// `x · Wᵀ + b`, with W 8-bit when the checkpoint stores it so.
    private func linear(_ x: MLXArray, _ name: String) throws -> MLXArray {
        let w = try weight("\(name).weight")
        var y: MLXArray
        if let scales = weights["\(name).scales"] {
            y = quantizedMM(x, w, scales: scales, biases: weights["\(name).biases"], transpose: true,
                            groupSize: CohereConversion.groupSize, bits: CohereConversion.bits)
        } else {
            y = matmul(x, w.T)
        }
        if let bias = weights["\(name).bias"] { y = y + bias }
        return y
    }

    /// A depthwise convolution has a group for each of its kernels.
    private func conv2d(_ x: MLXArray, _ name: String, stride: Int = 1, padding: Int = 0,
                        depthwise: Bool = false) throws -> MLXArray {
        let w = try weight("\(name).weight")
        return MLX.conv2d(x, w, stride: .init(stride), padding: .init(padding), groups: depthwise ? w.dim(0) : 1)
            + (try weight("\(name).bias"))
    }

    private func norm(_ x: MLXArray, _ name: String, _ eps: Float) throws -> MLXArray {
        MLXFast.rmsNorm(x, weight: try weight("\(name).weight"), eps: eps)
    }

    /// 1 × tokens × heads·headDim to 1 × heads × tokens × headDim, each head RMS-normalized.
    private func headNorm(_ x: MLXArray, _ name: String, _ heads: Int, _ headDim: Int, _ eps: Float) throws -> MLXArray {
        try norm(x.reshaped(1, -1, heads, headDim), name, eps).transposed(0, 2, 1, 3)
    }

    /// Rotate-half RoPE over the whole head, as the reference's default rope type.
    private func rope(_ x: MLXArray, _ headDim: Int, theta: Float, offset: Int) -> MLXArray {
        MLXFast.RoPE(x, dimensions: headDim, traditional: false, base: theta, scale: 1, offset: offset)
    }

    private func silu(_ x: MLXArray) -> MLXArray { x * sigmoid(x) }
}

enum CohereModelError: Error, CustomStringConvertible {
    case missing(String)
    var description: String {
        switch self { case .missing(let name): "The converted weights have no \(name)" }
    }
}
