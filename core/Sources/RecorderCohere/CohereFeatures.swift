import Accelerate
import Foundation

/// The model's input: the reference feature extractor's normalized log-mel spectrogram, from `processor_config.json`.
///
/// The reference adds dither seeded by the input length before everything else. That is left out: the samples' recorded
/// outputs match the original NeMo pipeline, which does not dither.
struct CohereFeatures: Sendable {
    let sampleRate: Int
    let mels: Int
    let fftSize: Int
    let windowLength: Int
    let hop: Int
    let preemphasis: Float
    /// `mels` rows of `bins` weights.
    let filterbank: [Float]
    var bins: Int { fftSize / 2 + 1 }

    /// The reference's `LOG_ZERO_GUARD_VALUE` and `EPSILON`.
    static let logGuard: Float = 0x1p-24
    static let epsilon: Float = 1e-5

    private struct Config: Decodable {
        let featureExtractor: FeatureExtractor
        struct FeatureExtractor: Decodable {
            let featureSize: Int, samplingRate: Int, nFft: Int, winLength: Int, hopLength: Int
            let preemphasis: Float
        }
    }

    init(processorConfig url: URL) throws {
        let decoder = JSONDecoder(); decoder.keyDecodingStrategy = .convertFromSnakeCase
        let config = try decoder.decode(Config.self, from: Data(contentsOf: url)).featureExtractor
        self.init(sampleRate: config.samplingRate, mels: config.featureSize, fftSize: config.nFft,
                  windowLength: config.winLength, hop: config.hopLength, preemphasis: config.preemphasis)
    }

    init(sampleRate: Int, mels: Int, fftSize: Int, windowLength: Int, hop: Int, preemphasis: Float) {
        self.sampleRate = sampleRate; self.mels = mels; self.fftSize = fftSize
        self.windowLength = windowLength; self.hop = hop; self.preemphasis = preemphasis
        filterbank = Self.filterbank(mels: mels, bins: fftSize / 2 + 1, sampleRate: sampleRate)
    }

    /// Triangular filters spaced on the Slaney mel scale from 0 Hz to Nyquist, each normalized to unit area
    /// (Slaney norm), as `transformers.audio_utils.mel_filter_bank` builds them. In Double, rounded to Float at the end.
    static func filterbank(mels: Int, bins: Int, sampleRate: Int) -> [Float] {
        let logStep = 27.0 / log(6.4)
        func mel(_ hertz: Double) -> Double { hertz < 1_000 ? 3 * hertz / 200 : 15 + log(hertz / 1_000) * logStep }
        func hertz(_ mel: Double) -> Double { mel < 15 ? 200 * mel / 3 : 1_000 * exp((mel - 15) / logStep) }
        let top = mel(Double(sampleRate / 2))
        let edges = (0..<(mels + 2)).map { hertz(top * Double($0) / Double(mels + 1)) }
        let frequencies = (0..<bins).map { Double(sampleRate / 2) * Double($0) / Double(bins - 1) }
        var weights = [Float](repeating: 0, count: mels * bins)
        for filter in 0..<mels {
            let low = edges[filter], center = edges[filter + 1], high = edges[filter + 2]
            let norm = 2 / (high - low)
            for bin in 0..<bins {
                let rising = (frequencies[bin] - low) / (center - low)
                let falling = (high - frequencies[bin]) / (high - center)
                weights[filter * bins + bin] = Float(max(0, min(rising, falling)) * norm)
            }
        }
        return weights
    }

    /// `torch.hann_window(length, periodic=False)`.
    static func hannWindow(_ length: Int) -> [Float] {
        (0..<length).map { Float(0.5 - 0.5 * cos(2 * Double.pi * Double($0) / Double(length - 1))) }
    }

    /// Row-major `frames` × `mels`, one frame per `hop` samples (the reference masks its last, padding-only frame).
    /// Each mel is normalized to zero mean and unit (n - 1) deviation over the frames. Nil below two frames, where the
    /// deviation is undefined.
    func logMel(_ samples: [Float]) -> (frames: Int, values: [Float])? {
        let frames = samples.count / hop
        guard frames >= 2 else { return nil }
        var emphasized = samples
        for index in stride(from: samples.count - 1, to: 0, by: -1) { emphasized[index] -= preemphasis * samples[index - 1] }

        let power = powerSpectrum(emphasized, frames: frames)
        var transposed = [Float](repeating: 0, count: bins * mels)
        vDSP_mtrans(filterbank, 1, &transposed, 1, vDSP_Length(bins), vDSP_Length(mels))
        var values = [Float](repeating: 0, count: frames * mels)
        vDSP_mmul(power, 1, transposed, 1, &values, 1, vDSP_Length(frames), vDSP_Length(mels), vDSP_Length(bins))
        vDSP.add(Self.logGuard, values, result: &values)
        var count = Int32(values.count)
        values.withUnsafeMutableBufferPointer { vvlogf($0.baseAddress!, $0.baseAddress!, &count) }

        for mel in 0..<mels {
            var sum: Double = 0
            for frame in 0..<frames { sum += Double(values[frame * mels + mel]) }
            let mean = sum / Double(frames)
            var squares: Double = 0
            for frame in 0..<frames { let d = Double(values[frame * mels + mel]) - mean; squares += d * d }
            let scale = 1 / ((squares / Double(frames - 1)).squareRoot() + Double(Self.epsilon))
            for frame in 0..<frames { values[frame * mels + mel] = Float((Double(values[frame * mels + mel]) - mean) * scale) }
        }
        return (frames, values)
    }

    /// `torch.stft(center=True, pad_mode="constant")` with the window centered in `fftSize`, then |X|².
    /// Row-major `frames` × `bins`.
    private func powerSpectrum(_ samples: [Float], frames: Int) -> [Float] {
        let log2n = vDSP_Length(log2(Double(fftSize)))
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(setup) }
        let window = Self.hannWindow(windowLength)
        let half = fftSize / 2, inset = (fftSize - windowLength) / 2
        var power = [Float](repeating: 0, count: frames * bins)
        var frame = [Float](repeating: 0, count: fftSize)
        var real = [Float](repeating: 0, count: half), imaginary = [Float](repeating: 0, count: half)
        for index in 0..<frames {
            // The padded signal starts `half` samples early; the window covers [inset, inset + windowLength).
            let first = index * hop - half + inset
            for offset in 0..<windowLength {
                let sample = first + offset
                frame[inset + offset] = sample >= 0 && sample < samples.count ? samples[sample] * window[offset] : 0
            }
            real.withUnsafeMutableBufferPointer { realBuffer in
                imaginary.withUnsafeMutableBufferPointer { imaginaryBuffer in
                    var split = DSPSplitComplex(realp: realBuffer.baseAddress!, imagp: imaginaryBuffer.baseAddress!)
                    frame.withUnsafeBytes {
                        vDSP_ctoz($0.bindMemory(to: DSPComplex.self).baseAddress!, 2, &split, 1, vDSP_Length(half))
                    }
                    vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
                }
            }
            // vDSP's real FFT returns twice the transform, with the Nyquist term packed into the first imaginary slot.
            let row = index * bins
            power[row] = real[0] * real[0] / 4
            power[row + half] = imaginary[0] * imaginary[0] / 4
            for bin in 1..<half { power[row + bin] = (real[bin] * real[bin] + imaginary[bin] * imaginary[bin]) / 4 }
        }
        return power
    }
}
