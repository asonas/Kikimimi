import Foundation
import Testing
@testable import RecorderCohere

private let features = CohereFeatures(sampleRate: 16_000, mels: 128, fftSize: 512, windowLength: 400, hop: 160,
                                      preemphasis: 0.97)

/// A tensor cut from the pinned Nano checkpoint by generate-fixtures.sh.
private func bf16Fixture(_ name: String) throws -> [Float] {
    let url = try #require(Bundle.module.url(forResource: name, withExtension: "bf16", subdirectory: "Fixtures"))
    let data = try Data(contentsOf: url)
    return stride(from: 0, to: data.count, by: 2).map {
        Float(bitPattern: (UInt32(data[$0]) | UInt32(data[$0 + 1]) << 8) << 16)
    }
}

/// Within bf16 rounding of `expected`: 8 significant bits.
private func expectClose(_ actual: [Float], _ expected: [Float], _ what: String) {
    #expect(actual.count == expected.count, "\(what): \(actual.count) values against \(expected.count)")
    let worst = zip(actual, expected).enumerated().max { abs($0.1.0 - $0.1.1) / max(abs($0.1.1), 1e-12)
                                                         < abs($1.1.0 - $1.1.1) / max(abs($1.1.1), 1e-12) }
    guard let (index, (value, reference)) = worst else { return }
    #expect(abs(value - reference) <= abs(reference) / 256 + 1e-12, "\(what)[\(index)]: \(value) against \(reference)")
}

@Test func melFilterbankMatchesTheOneStoredWithTheCheckpoint() throws {
    expectClose(features.filterbank, try bf16Fixture("mel-filterbank-128x257"), "filterbank")
}

@Test func stftWindowMatchesTheOneStoredWithTheCheckpoint() throws {
    expectClose(CohereFeatures.hannWindow(400), try bf16Fixture("stft-window-400"), "window")
}

@Test func featuresReadTheProcessorConfig() throws {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".json")
    defer { try? FileManager.default.removeItem(at: url) }
    try Data(#"{"feature_extractor":{"feature_size":128,"sampling_rate":16000,"n_fft":512,"win_length":400,"hop_length":160,"preemphasis":0.97,"dither":1e-05}}"#.utf8)
        .write(to: url)
    let read = try CohereFeatures(processorConfig: url)
    #expect(read.filterbank == features.filterbank)
    let shape: [Int] = [read.mels, read.fftSize, read.windowLength, read.hop]
    #expect(shape == [128, 512, 400, 160])
}

@Test func oneFramePerHopEachMelNormalized() throws {
    var generator = SystemRandomNumberGenerator()
    let noise = (0..<16_050).map { _ in Float.random(in: -0.5...0.5, using: &generator) }
    let (frames, values) = try #require(features.logMel(noise))
    #expect(frames == 100)
    #expect(values.count == 100 * 128)
    for mel in [0, 40, 127] {
        let column = (0..<frames).map { Double(values[$0 * 128 + mel]) }
        let mean = column.reduce(0, +) / Double(frames)
        let deviation = (column.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / Double(frames - 1)).squareRoot()
        #expect(abs(mean) < 1e-4); #expect(abs(deviation - 1) < 1e-3)
    }
    #expect(features.logMel([Float](repeating: 0.1, count: 319)) == nil)
}

// Frame t's window is centered on sample 160 t, so a click at sample 8000 lands in frames 49 to 51 and nowhere else.
@Test func framesAreCenteredOnTheirHop() throws {
    var click = [Float](repeating: 0, count: 16_000)
    click[8_000] = 1
    let (frames, values) = try #require(features.logMel(click))
    let energy = (0..<frames).map { frame in (0..<128).reduce(Float(0)) { $0 + values[frame * 128 + $1] } }
    #expect(energy.firstIndex(of: energy.max()!) == 50)
    let quiet = energy[0]
    #expect(energy.indices.filter { energy[$0] != quiet } == [49, 50, 51])
}

@Test func aToneRaisesItsOwnMelOnlyWhileItSounds() throws {
    let tone = (0..<16_000).map { 0.5 * sin(2 * Float.pi * 1_000 * Float($0) / 16_000) }
    let (_, values) = try #require(features.logMel([Float](repeating: 0, count: 16_000) + tone))
    // The filter whose peak is nearest 1 kHz.
    let row = (0..<128).max { features.filterbank[$0 * 257 + 32] < features.filterbank[$1 * 257 + 32] }!
    #expect(values[98 * 128 + row] < -0.5)
    #expect(values[102 * 128 + row] > 0.5)
}
