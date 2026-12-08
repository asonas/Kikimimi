import AVFoundation
import Foundation
import RecorderCore

/// Any file AVFoundation reads, converted to 16 kHz mono float a block at a time, so a long recording is never held whole.
final class MonoAudioFile: MonoAudioSource {
    private let file: AVAudioFile
    private let converter: AVAudioConverter
    private let output: AVAudioFormat
    private let input: AVAudioPCMBuffer
    private var finished = false
    let estimatedSamples: Int

    init(url: URL) throws {
        file = try AVAudioFile(forReading: url)
        guard let output = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: Double(CohereWindows.sampleRate),
                                         channels: 1, interleaved: false),
              let converter = AVAudioConverter(from: file.processingFormat, to: output),
              let input = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192)
        else { throw TranscriberError.engine("Unsupported audio: \(url.lastPathComponent)") }
        // Recordings are mono. A file with more channels is mixed down rather than read from its first channel only.
        converter.downmix = true
        self.output = output; self.converter = converter; self.input = input
        estimatedSamples = Int((Double(file.length) * output.sampleRate / file.processingFormat.sampleRate).rounded())
    }

    func read(_ count: Int) throws -> [Float] {
        guard !finished, count > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: output, frameCapacity: AVAudioFrameCount(count)) else { return [] }
        var readError: (any Error)?
        var error: NSError?
        let status = converter.convert(to: buffer, error: &error) { [file, input] requested, status in
            guard file.framePosition < file.length else { status.pointee = .endOfStream; return nil }
            do {
                let frames = min(Int64(min(requested, input.frameCapacity)), file.length - file.framePosition)
                try file.read(into: input, frameCount: AVAudioFrameCount(frames))
                status.pointee = input.frameLength > 0 ? .haveData : .endOfStream
                return input.frameLength > 0 ? input : nil
            } catch { readError = error; status.pointee = .endOfStream; return nil }
        }
        if let readError { throw readError }
        if let error { throw error }
        if status == .error { throw TranscriberError.engine("Audio conversion failed") }
        if status == .endOfStream { finished = true }
        guard let channel = buffer.floatChannelData?[0] else { return [] }
        return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
    }
}
