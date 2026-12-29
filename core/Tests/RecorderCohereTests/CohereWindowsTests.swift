import RecorderCore
import Testing
@testable import RecorderCohere

private final class WindowAudio: MonoAudioSource {
    let estimatedSamples: Int
    private var offset = 0
    init(_ count: Int) { estimatedSamples = count }
    func read(_ count: Int) throws -> [Float] {
        let length = min(count, min(17_123, estimatedSamples - offset))
        offset += length
        return [Float](repeating: 0.1, count: length)
    }
}

@Test func voiceCutsKeepOverlapsAndRemoveBriefBackchannels() {
    #expect(VoiceCuts([.init(start: 0, end: 4, voice: 0), .init(start: 1, end: 1.5, voice: 1)]).ranges.isEmpty)
    // The first voice remains active throughout the nested turn.
    #expect(VoiceCuts([.init(start: 0, end: 4, voice: 0), .init(start: 1, end: 2, voice: 1)]).ranges.isEmpty)
    let brief: [SpeakerTurn] = [.init(start: 0, end: 2, voice: 0), .init(start: 2, end: 2.5, voice: 1),
                                .init(start: 2.5, end: 5, voice: 0)]
    #expect(VoiceCuts(brief).ranges.isEmpty)
    let full: [SpeakerTurn] = [.init(start: 0, end: 2, voice: 0), .init(start: 2, end: 3, voice: 1),
                               .init(start: 3, end: 5, voice: 0)]
    #expect(VoiceCuts(full).ranges == [17..<23, 27..<33])
    #expect(VoiceCuts([.init(start: 0, end: 2, voice: 0), .init(start: 1, end: 4, voice: 1)]).ranges == [17..<23])
    #expect(VoiceCuts([.init(start: -.infinity, end: 1, voice: 0), .init(start: 0, end: .greatestFiniteMagnitude, voice: 1),
                       .init(start: 3, end: 2, voice: 0)]).ranges.isEmpty)
    #expect(VoiceCuts([.init(start: -2, end: 2, voice: 0), .init(start: 60_000, end: 60_002, voice: 1)])
        .ranges == [599_953..<600_003])
}

@Test func voiceCutsSortBeforeRoundingAndKeepInputOrderOnTies() {
    let later = SpeakerTurn(start: 0.04, end: 4, voice: 1)
    let earlier = SpeakerTurn(start: 0.01, end: 2, voice: 0)
    #expect(VoiceCuts([later, earlier]).ranges == [17..<23])
    #expect(VoiceCuts([.init(start: 0, end: 4, voice: 1), .init(start: 0, end: 2, voice: 0)]).ranges.isEmpty)
}

@Test func voiceWindowsPartitionRandomLengthsAndStayWithinPaddedLimit() throws {
    var seed: UInt64 = 17
    for _ in 0..<24 {
        seed = seed &* 6_364_136_223_846_793_005 &+ 1
        let count = Int(seed % 1_300_000) + 1
        let turns: [SpeakerTurn] = [.init(start: 0, end: 1, voice: 0), .init(start: 1, end: 3, voice: 1),
                                   .init(start: 90, end: 92, voice: 2), .init(start: 900, end: 902, voice: 3)]
        let source = WindowAudio(count)
        var windows = CohereWindows(cuts: VoiceCuts(turns)), end = 0
        while let window = try windows.next(from: source) {
            #expect(window.start == end)
            #expect(!window.samples.isEmpty)
            #expect(window.samples.count <= CohereWindows.maxSamples - 6_400)
            end = window.end
        }
        #expect(end == count)
    }
}
