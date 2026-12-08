import Foundation
import MLX
import Testing
@testable import RecorderCohere

// MLX ends the process on an error when no handler is in scope. Loading and decoding throw instead, so a model that fails
// during a recording ends only its transcript. Runs MLX on the GPU, so only with IR_INTEGRATION=1.
//   IR_INTEGRATION=1 mise run test --filter CohereMLXErrorTests
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["IR_INTEGRATION"] == "1"))
struct CohereMLXErrorTests {
    @Test func weightsThatDoNotFitThrowAtLoad() throws {
        let fitting = try model(encoderLayers: 1); defer { try? FileManager.default.removeItem(at: fitting) }
        _ = try CohereModel(folder: fitting, dtype: .float32)

        let misfit = try model(encoderLayers: 1, batchNormWidth: 3); defer { try? FileManager.default.removeItem(at: misfit) }
        #expect(throws: MLXError.self) { try CohereModel(folder: misfit, dtype: .float32) }
    }

    @Test func inputThatDoesNotFitThrowsWhileDecoding() throws {
        let folder = try model(); defer { try? FileManager.default.removeItem(at: folder) }
        let model = try CohereModel(folder: folder, dtype: .float32)
        _ = try model.decode(Array(repeating: 0, count: 16 * 16), frames: 16, mels: 16, prompt: [1], maxTokens: 4)

        #expect(throws: MLXError.self) {
            try model.decode(Array(repeating: 0, count: 16 * 32), frames: 16, mels: 32, prompt: [1], maxTokens: 4)
        }
    }

    /// Converted weights for 16 mel bins, with `encoderLayers` layers of which only the BatchNorm is there, and one decoder
    /// layer, whose cross-attention carries a failed encoding into the scores.
    private func model(encoderLayers: Int = 0, batchNormWidth: Int = 4) throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let config = """
            {"encoder_config": {"hidden_size": 4, "num_hidden_layers": \(encoderLayers), "num_attention_heads": 1,
                                "conv_kernel_size": 9, "rms_norm_eps": 1e-5, "rope_parameters": {"rope_theta": 10000}},
             "decoder_config": {"hidden_size": 4, "num_hidden_layers": 1, "num_attention_heads": 1, "num_key_value_heads": 1,
                                "head_dim": 4, "rms_norm_eps": 1e-5, "rope_parameters": {"rope_theta": 10000},
                                "eos_token_id": 3}}
            """
        try Data(config.utf8).write(to: folder.appendingPathComponent("config.json"))
        // Three stride-2 convolutions take 16 mel bins to 2, in 2 channels: 4 values a frame into the encoder.
        var weights: [String: MLXArray] = [
            "encoder.pre_encode.out.weight": .ones([4, 4]), "encoder.pre_encode.out.bias": .zeros([4]),
            "encoder.final_norm.weight": .ones([4]),
            "transf_decoder._decoder.encoder_bridge.weight": .ones([4, 4]),
            "transf_decoder._decoder.embedding.token_embedding.weight": .ones([8, 4]),
            "transf_decoder._decoder.final_norm.weight": .ones([4]),
        ]
        for (index, shape) in [(0, [2, 3, 3, 1]), (2, [2, 3, 3, 1]), (3, [2, 1, 1, 2]), (5, [2, 3, 3, 1]), (6, [2, 1, 1, 2])] {
            weights["encoder.pre_encode.conv.\(index).weight"] = .ones(shape)
            weights["encoder.pre_encode.conv.\(index).bias"] = .zeros([2])
        }
        let layer = "transf_decoder._decoder.layers.0"
        for attention in ["self_attention", "cross_attention"] {
            for projection in ["q_proj", "k_proj", "v_proj", "o_proj"] { weights["\(layer).\(attention).\(projection).weight"] = .ones([4, 4]) }
            for norm in ["q_norm", "k_norm"] { weights["\(layer).\(attention).\(norm).weight"] = .ones([4]) }
        }
        for norm in ["self_norm", "cross_norm", "ffn_norm"] { weights["\(layer).\(norm).weight"] = .ones([4]) }
        weights["\(layer).ffn.gate_proj.weight"] = .ones([8, 4]); weights["\(layer).ffn.up_proj.weight"] = .ones([8, 4])
        weights["\(layer).ffn.down_proj.weight"] = .ones([4, 8])
        for layer in 0..<encoderLayers {
            let norm = "encoder.layers.\(layer).conv.batch_norm"
            weights["\(norm).running_mean"] = .zeros([4]); weights["\(norm).running_var"] = .ones([4])
            weights["\(norm).weight"] = .ones([batchNormWidth]); weights["\(norm).bias"] = .zeros([4])
        }
        try save(arrays: weights, url: folder.appendingPathComponent(CohereSpec.convertedWeights))
        return folder
    }
}
