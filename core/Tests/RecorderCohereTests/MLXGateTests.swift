import Foundation
import MLX
import Testing

// Whether `swift test` finds MLX's compiled Metal library at run time. The Cohere integration tests depend on it.
//   IR_INTEGRATION=1 mise run test --filter mlxRunsUnderSwiftTest
@Test(.enabled(if: ProcessInfo.processInfo.environment["IR_INTEGRATION"] == "1"))
func mlxRunsUnderSwiftTest() {
    let a = MLXArray([1, 2, 3, 4] as [Float], [2, 2])
    let b = MLXArray([5, 6, 7, 8] as [Float], [2, 2])
    let product = matmul(a, b)
    eval(product)
    #expect(product.asArray(Float.self) == [19, 22, 43, 50])
    #expect(Device.defaultDevice().deviceType == .gpu)
}
