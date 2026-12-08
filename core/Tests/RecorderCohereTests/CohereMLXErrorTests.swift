import Foundation
import MLX
import Testing
@testable import RecorderCohere

// MLX ends the process on an error when no handler is in scope, and MLX Swift traps when it reads the shape or a value
// of an array that failed. Loading and decoding throw instead, so a model that fails during a recording ends only its
// transcript. Runs MLX on the GPU, so only with IR_INTEGRATION=1.
//   IR_INTEGRATION=1 mise run test --filter CohereMLXErrorTests
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["IR_INTEGRATION"] == "1"))
struct CohereMLXErrorTests {
    private static let silence: [Float] = Array(repeating: 0, count: 16 * 16)

    @Test func weightsThatDoNotFitThrowAtLoad() throws {
        let fitting = try model(encoderLayers: 1); defer { try? FileManager.default.removeItem(at: fitting) }
        _ = try CohereModel(folder: fitting, dtype: .float32)

        let misfit = try model(encoderLayers: 1, misfits: ["encoder.layers.0.conv.batch_norm.weight": [3]])
        defer { try? FileManager.default.removeItem(at: misfit) }
        #expect(throws: MLXError.self) { try CohereModel(folder: misfit, dtype: .float32) }
    }

    @Test func inputThatDoesNotFitThrowsWhileDecoding() throws {
        let folder = try model(); defer { try? FileManager.default.removeItem(at: folder) }
        let model = try CohereModel(folder: folder, dtype: .float32)
        _ = try model.decode(Self.silence, frames: 16, mels: 16, prompt: [1], maxTokens: 4)

        #expect(throws: MLXError.self) {
            try model.decode(Array(repeating: 0, count: 16 * 32), frames: 16, mels: 32, prompt: [1], maxTokens: 4)
        }
    }

    // A layer that fails ahead of a read: the encoder's convolution splits its output into two halves and an odd width
    // cannot be split, and the decoder's failed output is taken at its last position on the way to the scores.
    @Test(arguments: [("encoder.layers.0.conv.pointwise_conv1.weight", [7, 4]),
                      ("transf_decoder._decoder.layers.0.ffn.down_proj.weight", [4, 7])])
    func aLayerThatDoesNotFitThrowsWhileDecoding(_ name: String, _ shape: [Int]) throws {
        let fitting = try model(encoderLayers: 1); defer { try? FileManager.default.removeItem(at: fitting) }
        _ = try CohereModel(folder: fitting, dtype: .float32).decode(Self.silence, frames: 16, mels: 16, prompt: [1], maxTokens: 4)

        let misfit = try model(encoderLayers: 1, misfits: [name: shape]); defer { try? FileManager.default.removeItem(at: misfit) }
        let model = try CohereModel(folder: misfit, dtype: .float32)
        #expect(throws: MLXError.self) { try model.decode(Self.silence, frames: 16, mels: 16, prompt: [1], maxTokens: 4) }
    }

    /// Converted weights for 16 mel bins, all 4 wide: `encoderLayers` encoder layers and one decoder layer, whose
    /// cross-attention carries a failed encoding into the scores. `misfits` replaces the shapes of the weights it names.
    private func model(encoderLayers: Int = 0, misfits: [String: [Int]] = [:]) throws -> URL {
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
        var shapes: [String: [Int]] = [
            "encoder.pre_encode.out.weight": [4, 4], "encoder.pre_encode.out.bias": [4], "encoder.final_norm.weight": [4],
            "transf_decoder._decoder.encoder_bridge.weight": [4, 4],
            "transf_decoder._decoder.embedding.token_embedding.weight": [8, 4],
            "transf_decoder._decoder.final_norm.weight": [4],
        ]
        for (index, shape) in [(0, [2, 3, 3, 1]), (2, [2, 3, 3, 1]), (3, [2, 1, 1, 2]), (5, [2, 3, 3, 1]), (6, [2, 1, 1, 2])] {
            shapes["encoder.pre_encode.conv.\(index).weight"] = shape
            shapes["encoder.pre_encode.conv.\(index).bias"] = [2]
        }
        func feedForward(_ prefix: String) {
            shapes["\(prefix).gate_proj.weight"] = [8, 4]; shapes["\(prefix).up_proj.weight"] = [8, 4]
            shapes["\(prefix).down_proj.weight"] = [4, 8]
        }
        for layer in 0..<encoderLayers {
            let prefix = "encoder.layers.\(layer)"
            for norm in ["norm_feed_forward1", "norm_self_att", "norm_conv", "norm_feed_forward2"] { shapes["\(prefix).\(norm).weight"] = [4] }
            feedForward("\(prefix).feed_forward1"); feedForward("\(prefix).feed_forward2")
            for projection in ["linear_q", "linear_k", "linear_v", "linear_out"] { shapes["\(prefix).self_attn.\(projection).weight"] = [4, 4] }
            for norm in ["q_norm", "k_norm"] { shapes["\(prefix).self_attn.\(norm).weight"] = [4] }
            shapes["\(prefix).conv.pointwise_conv1.weight"] = [8, 4]; shapes["\(prefix).conv.pointwise_conv2.weight"] = [4, 4]
            shapes["\(prefix).conv.depthwise_conv.weight"] = [4, 9, 1]; shapes["\(prefix).conv.depthwise_conv.bias"] = [4]
            for value in ["running_mean", "running_var", "weight", "bias"] { shapes["\(prefix).conv.batch_norm.\(value)"] = [4] }
        }
        let layer = "transf_decoder._decoder.layers.0"
        for attention in ["self_attention", "cross_attention"] {
            for projection in ["q_proj", "k_proj", "v_proj", "o_proj"] { shapes["\(layer).\(attention).\(projection).weight"] = [4, 4] }
            for norm in ["q_norm", "k_norm"] { shapes["\(layer).\(attention).\(norm).weight"] = [4] }
        }
        for norm in ["self_norm", "cross_norm", "ffn_norm"] { shapes["\(layer).\(norm).weight"] = [4] }
        feedForward("\(layer).ffn")
        for (name, shape) in misfits {
            #expect(shapes[name] != nil, "No weight named \(name)")
            shapes[name] = shape
        }
        try save(arrays: shapes.mapValues { MLXArray.ones($0) }, url: folder.appendingPathComponent(CohereSpec.convertedWeights))
        return folder
    }
}
