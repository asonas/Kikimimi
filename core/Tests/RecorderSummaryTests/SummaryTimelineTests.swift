import Foundation
import RecorderCore
import Testing
@testable import RecorderSummary

private let timelineTranscript = "[00:12:30 相手] 提案\n[25:00:00] 自分: 確認"
private let legacySummary = "## 概要\n概要\n\n## 主な話題\n- 話題\n## 決まったこと\n- 決定\n## 未解決の論点・質問\n- 質問\n## 次のステップ\n- 作業\n"

@Test(arguments: ["5:30", "0:12:30", "00:99:99", "00:12:30:", "00:12:30 -", "00:12:30　", "00:12:30　〜　00:15:00　", "10:30"])
func timelineRecognizesIrregularClocks(clock: String) {
    let input = "## 時系列　\r\n### \(clock) 話題\n- 10:30開始\n"
    #expect(SummaryOutput.split(input, transcript: "").summary == "## 時系列　\r\n### 話題\n- 10:30開始\n")
    if clock != "00:99:99" {
        let transcript = "[00:05:30 相手] A\n[00:12:30 相手] B\n[00:10:30 相手] C"
        let time = clock == "5:30" ? "00:05:30" : clock == "10:30" ? "00:10:30" : "00:12:30"
        #expect(SummaryOutput.split(input, transcript: transcript).summary == "## 時系列　\r\n### \(time) 話題\n- 10:30開始\n")
    }
}

@Test func timelineReadsClockWithoutSeparatorAndPreservesAbsentTimelineBytes() {
    #expect(SummaryOutput.split("## 時系列\n### 10:30開始の件", transcript: "").summary == "## 時系列\n### 開始の件")
    let text = "## 概要　\r\n### 00:99:99: 話題　\r\n"
    #expect(SummaryOutput.split(text, transcript: "").summary.utf8.elementsEqual(text.utf8))
}

@Test func timelineKeepsTimesFoundInTranscript() {
    let text = "## 時系列\n### 00:12:30 提案\n- 相手が提案\n\n### 25:00:00 確認\n- 自分が確認\n"
    #expect(SummaryOutput.split(text, transcript: timelineTranscript).summary == text)
}

@Test func timelineRemovesOnlyUnknownTimesAndEmptyHeadings() {
    let text = "## 時系列\n### 00:10:00 提案\n- 内容\n\n### 00:11:00\n- 続き\n### 時刻なし\n"
    #expect(SummaryOutput.split(text, transcript: timelineTranscript).summary
        == "## 時系列\n### 提案\n- 内容\n\n- 続き\n### 時刻なし\n")
}

@Test(arguments: ["00:12:30", "[00:12:30]", "12:30", "[12:30]", "00:12:30〜00:15:00",
                  "00:12:30~00:15:00", "00:12:30-00:15:00", "00:12:30–00:15:00", "00:12:30—00:15:00"])
func timelineNormalizesClockForms(clock: String) {
    #expect(SummaryOutput.split("## 時系列\n### \(clock) 話題", transcript: timelineTranscript).summary
        == "## 時系列\n### 00:12:30 話題")
}

@Test func timelineLeavesOtherSectionsAndBulletTimesUntouched() {
    let text = "## 概要\n### 00:10:00 概要\n15時から10:30に\n## 時系列\n### 00:12:30 話題\n- 00:10:00 の発言\n\n## その他\n### 00:10:00 他\n# 終わり\n### 00:10:00 他\n"
    #expect(SummaryOutput.split(text, transcript: timelineTranscript).summary == text)
}

@Test func timelineValidationAndReferenceSplittingWorkTogether() {
    let output = SummaryOutput.split("## 時系列\n### 00:10:00 話題\n- 内容\n\n## 参照資料の1行要約\n- [R1] 資料", transcript: timelineTranscript)
    #expect(output.summary == "## 時系列\n### 話題\n- 内容")
    #expect(output.oneLines == ["R1": "資料"])
}

@Test func legacySummaryPassesThroughWithoutByteChanges() {
    #expect(SummaryOutput.split(legacySummary, transcript: timelineTranscript).summary.utf8.elementsEqual(legacySummary.utf8))
}

@Test func legacySummaryRemainsEarlierMeetingData() {
    let earlier = EarlierSummary(meeting: EarlierMeeting(id: UUID(), startedAt: Date(timeIntervalSince1970: 0), title: nil), text: legacySummary)
    #expect(PromptText.previousMeetingBlock(earlier).contains("\n" + legacySummary + "\n</previous_meeting>"))
}

@Test func summaryInstructionsUseTimelineInsteadOfCategoryHeadings() {
    #expect(SummaryPrompt.instructions.contains("\n" + SummaryPrompt.timelineHeading + "\n"))
    for heading in ["## 決まったこと", "## 未解決の論点・質問", "## 次のステップ", "## 主な話題"] {
        #expect(!SummaryPrompt.instructions.contains(heading))
    }
}
