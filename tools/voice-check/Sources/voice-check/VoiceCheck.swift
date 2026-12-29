import AVFoundation
import Darwin
import Foundation
import RecorderCore
import RecorderWhisper

struct CheckError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

struct Interval: Codable {
    var start: Double
    var end: Double
}

struct Turn: Codable {
    var start: Double
    var end: Double
    var voice: Int
    var value: SpeakerTurn { SpeakerTurn(start: start, end: end, voice: voice) }
}

struct Assignment: Encodable { var assigned: [Int?] }
struct Separation: Encodable {
    var turns: [Turn]
    var assigned: [Int?]
    var seconds: Double
}

func read<T: Decodable>(_ path: String, as type: T.Type) throws -> T {
    try JSONDecoder().decode(type, from: Data(contentsOf: URL(fileURLWithPath: path)))
}

func write<T: Encodable>(_ value: T, to path: String) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(value).write(to: URL(fileURLWithPath: path), options: .atomic)
}

func segments(_ path: String) throws -> [EngineSegment] {
    let intervals = try read(path, as: [Interval].self)
    // Normalize individually so unsorted input retains its exact positional meaning.
    let result = try intervals.flatMap { interval -> [EngineSegment] in
        guard interval.start.isFinite, interval.end.isFinite,
              interval.start >= 0, interval.end >= interval.start,
              Float(interval.end).isFinite else { throw CheckError("Invalid segment interval") }
        return EngineOutput.normalize([
            EngineSegmentDTO(start: Float(interval.start), end: Float(interval.end), text: "x",
                             avgLogprob: 0, noSpeechProb: 0, compressionRatio: 1)
        ], audioDuration: .infinity)
    }
    guard result.count == intervals.count else { throw CheckError("Normalization changed segment count") }
    return result
}

@main struct VoiceCheck {
    static func main() async {
        do { try await run() }
        catch {
            // SDK errors can contain recognized text or local data; never echo them.
            let message = (error as? CheckError)?.message ?? "Operation failed; check input files and installed models"
            FileHandle.standardError.write(Data(("Error: " + message + "\n").utf8))
            exit(1)
        }
    }

    static func run() async throws {
        let args = Array(CommandLine.arguments.dropFirst())
        guard let command = args.first else { throw CheckError("Expected install, separate, assign, or transcribe") }
        let required: Set<String>
        switch command {
        case "install": required = ["--models"]
        case "separate": required = ["--models", "--audio", "--segments", "--out"]
        case "assign": required = ["--turns", "--segments", "--out"]
        case "transcribe": required = ["--models", "--audio", "--out"]
        default: throw CheckError("Unknown command")
        }
        var options: [String: String] = [:]
        var index = 1
        while index < args.count {
            let key = args[index]
            guard required.contains(key), options[key] == nil, index + 1 < args.count,
                  !args[index + 1].hasPrefix("--") else { throw CheckError("Invalid or duplicate option") }
            options[key] = args[index + 1]
            index += 2
        }
        guard Set(options.keys) == required else { throw CheckError("Missing required options") }
        if command == "assign" {
            let turns = try read(options["--turns"]!, as: [Turn].self)
            try write(Assignment(assigned: VoiceAssignment.assign(turns.map(\.value),
                      to: segments(options["--segments"]!))), to: options["--out"]!)
            return
        }
        let base = URL(fileURLWithPath: options["--models"]!, isDirectory: true)
        let slot = ModelSlot()
        if command == "install" {
            let separator = LiveWhisper.voiceSeparator(base: base, slot: slot)
            try await separator.install { status in
                switch status {
                case .ready: print("Ready")
                case .downloading: print("Downloading")
                case .optimizing: print("Optimizing")
                default: print("Installing")
                }
            }
            guard await separator.status() == .ready else { throw CheckError("Separator is not ready") }
            print("Ready")
            return
        }
        let audio = URL(fileURLWithPath: options["--audio"]!)
        if command == "separate" {
            let input = try segments(options["--segments"]!)
            let separator = LiveWhisper.voiceSeparator(base: base, slot: slot)
            guard await separator.status() == .ready else { throw CheckError("Separator is not ready; install explicitly") }
            let clock = ContinuousClock()
            let start = clock.now
            let turns = try await separator.turns(in: audio, speakers: nil)
            let elapsed = start.duration(to: clock.now).components
            let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
            try write(Separation(turns: turns.map { Turn(start: $0.start, end: $0.end, voice: $0.voice) },
                                 assigned: VoiceAssignment.assign(turns, to: input), seconds: seconds),
                      to: options["--out"]!)
        } else {
            let engine = LiveWhisper.engine(base: base, slot: slot, variant: LiveWhisper.turboVariant)
            guard await engine.status() == .ready else { throw CheckError("Whisper engine is not ready") }
            let duration = try await AVURLAsset(url: audio).load(.duration).seconds
            guard duration.isFinite, duration > 0 else { throw CheckError("Invalid audio duration") }
            var tracks = PerTrack<URL>()
            tracks.remote = audio
            let raw = try await engine.transcribe(.init(audio: tracks, language: "ja", hint: [])) { _, _ in }
            guard let remote = raw.remote else { throw CheckError("Missing remote output") }
            let result = EngineOutput.normalize(remote, audioDuration: duration)
            try write(result.map { Interval(start: $0.start, end: $0.end) }, to: options["--out"]!)
        }
    }
}
