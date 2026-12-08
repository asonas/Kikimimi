import Foundation
import Testing
@testable import RecorderCohere

// ReadingPolicy drops a segment above 2.4, as for Whisper. A model stuck repeating itself must land above it.
@Test func compressionRatioSeparatesARepeatingTailFromASentence() {
    let sentence = "来週の打ち合わせでは、見積もりの前提と納期の調整について先に確認しておきたいと思います。"
    #expect(CohereMLXSession.compressionRatio(sentence) < 2.4)
    #expect(CohereMLXSession.compressionRatio(sentence + String(repeating: "はい、そうですね。", count: 30)) > 2.4)
    #expect(CohereMLXSession.compressionRatio("") == 0)
}
