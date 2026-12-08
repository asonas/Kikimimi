import Foundation
import MLX
import Testing
@testable import RecorderCohere

// Runs MLX on the GPU, so only with IR_INTEGRATION=1.
//   IR_INTEGRATION=1 mise run test --filter CohereConversionTests
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["IR_INTEGRATION"] == "1"))
struct CohereConversionTests {
    @Test func aSyntheticCheckpointConvertsTensorByTensor() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let source = folder.appendingPathComponent("model.bf16.safetensors")
        let destination = folder.appendingPathComponent("model.safetensors")

        MLXRandom.seed(7)
        func bf16(_ shape: [Int]) -> MLXArray { MLXRandom.normal(shape).asType(.bfloat16) }
        let original: [String: MLXArray] = [
            "encoder.layers.0.feed_forward1.gate_proj.weight": bf16([96, 128]),
            "encoder.layers.0.feed_forward1.gate_proj.bias": bf16([96]),
            "encoder.layers.0.conv.pointwise_conv1.weight": bf16([32, 64, 1]),
            "encoder.layers.0.conv.depthwise_conv.weight": bf16([16, 1, 9]),
            "encoder.layers.0.conv.batch_norm.running_var": bf16([16]),
            "encoder.layers.0.conv.batch_norm.num_batches_tracked": MLXArray(Int64(12)),
            "encoder.pre_encode.conv.0.weight": bf16([8, 1, 3, 3]),
            "transf_decoder._decoder.embedding.token_embedding.weight": bf16([40, 64]),
            "aux_ctc.proj.weight": bf16([10, 64]),
            "preprocessor.featurizer.fb": bf16([1, 4, 5]),
        ]
        try save(arrays: original, url: source)

        try CohereConversion.convert(source, to: destination)
        let (converted, metadata) = try loadArraysAndMetadata(url: destination)

        #expect(metadata["format"] == "1")
        #expect(Set(converted.keys) == [
            "encoder.layers.0.feed_forward1.gate_proj.weight", "encoder.layers.0.feed_forward1.gate_proj.scales",
            "encoder.layers.0.feed_forward1.gate_proj.biases", "encoder.layers.0.feed_forward1.gate_proj.bias",
            "encoder.layers.0.conv.pointwise_conv1.weight", "encoder.layers.0.conv.pointwise_conv1.scales",
            "encoder.layers.0.conv.pointwise_conv1.biases",
            "encoder.layers.0.conv.depthwise_conv.weight", "encoder.layers.0.conv.batch_norm.running_var",
            "encoder.pre_encode.conv.0.weight",
            "transf_decoder._decoder.embedding.token_embedding.weight",
        ])
        for (stem, matrix) in [("encoder.layers.0.feed_forward1.gate_proj", original["encoder.layers.0.feed_forward1.gate_proj.weight"]!),
                               ("encoder.layers.0.conv.pointwise_conv1",
                                original["encoder.layers.0.conv.pointwise_conv1.weight"]!.reshaped(32, 64))] {
            let packed = converted["\(stem).weight"]!, scales = converted["\(stem).scales"]!
            let biases = try #require(converted["\(stem).biases"])
            #expect(packed.dtype == .uint32)
            #expect(packed.shape == [matrix.dim(0), matrix.dim(1) * 8 / 32])
            #expect(scales.shape == [matrix.dim(0), matrix.dim(1) / 64])
            let expected = quantized(matrix, groupSize: 64, bits: 8)
            #expect(packed.arrayEqual(expected.wq).item(Bool.self))
            #expect(scales.arrayEqual(expected.scales).item(Bool.self))
            #expect(biases.arrayEqual(expected.biases!).item(Bool.self))
            // Half a step (one scale), plus bf16 rounding of the bias and of the result: 8 significant bits each.
            let restored = dequantized(packed, scales: scales, biases: biases, groupSize: 64, bits: 8).asType(.float32)
            let error = abs(restored - matrix.asType(.float32)).max().item(Float.self)
            let step = abs(scales.asType(.float32)).max().item(Float.self)
            let largest = abs(matrix.asType(.float32)).max().item(Float.self)
            #expect(error <= step / 2 + largest / 64, "\(stem): \(error) against a step of \(step)")
        }
        #expect(converted["encoder.layers.0.conv.depthwise_conv.weight"]!.arrayEqual(
                           original["encoder.layers.0.conv.depthwise_conv.weight"]!.transposed(0, 2, 1)).item(Bool.self))
        #expect(converted["encoder.pre_encode.conv.0.weight"]!.arrayEqual(
                           original["encoder.pre_encode.conv.0.weight"]!.transposed(0, 2, 3, 1)).item(Bool.self))
        for name in ["encoder.layers.0.feed_forward1.gate_proj.bias", "transf_decoder._decoder.embedding.token_embedding.weight"] {
            #expect(converted[name]!.arrayEqual(original[name]!).item(Bool.self), "\(name)")
        }
        #expect(converted["encoder.layers.0.conv.batch_norm.running_var"]!.dtype == .bfloat16)
    }
}
