import Testing
@testable import RecorderSummary

private let kept = """
    担当は田中さんで、締め切りは金曜です [00:12:03]。

    ## 入力の扱い
    メモとして残す
    """

@Test func theSectionAndAnythingThatCouldStartItAreHeldBackWhileStreaming() {
    for text in ["回答\n", "回答\n#", "回答\n## ", "回答\n## 入力", "回答\n## 入力の扱い", "回答\n\n## 入力の扱い\nメモと",
                 "回答\n## 入力の扱い\n残さない\n"] {
        #expect(LiveChatReplyTail.visible(streaming: text) == "回答", "\(text)")
    }
    #expect(LiveChatReplyTail.visible(streaming: "回答\n## 入金") == "回答\n## 入金")
    #expect(LiveChatReplyTail.visible(streaming: "回答\n- 担当") == "回答\n- 担当")
}

@Test func everyStreamedPrefixShowsOnlyTheStartOfTheAnswer() {
    let answer = LiveChatReplyTail.answer(kept)
    var prefix = ""
    for character in kept {
        prefix.append(character)
        let shown = LiveChatReplyTail.visible(streaming: prefix)
        #expect(answer.hasPrefix(shown), "\(prefix)")
        #expect(!shown.contains("入力の扱い") && !shown.contains("残す"), "\(prefix)")
    }
}

@Test func theAnswerIsTheTextBeforeTheSection() {
    #expect(LiveChatReplyTail.answer(kept) == "担当は田中さんで、締め切りは金曜です [00:12:03]。")
    #expect(LiveChatReplyTail.answer("まだ話されていません。\n\n") == "まだ話されていません。")
    // A section written twice: neither shows
    #expect(LiveChatReplyTail.answer("回答\n## 入力の扱い\n残さない\n## 入力の扱い\nメモとして残す") == "回答")
    // A last line that only looked like the start of the heading belongs to the answer once the reply is over
    #expect(LiveChatReplyTail.answer("回答\n##") == "回答\n##")
}

@Test func theInputIsKeptOnlyWhenTheSectionSaysSo() {
    #expect(LiveChatReplyTail.keepsInput(kept))
    #expect(LiveChatReplyTail.keepsInput("回答\n## 入力の扱い\n- メモとして残す"))
    #expect(LiveChatReplyTail.keepsInput("回答\n  ## 入力の扱い  \r\n\n   メモとして残す  \n"))
    #expect(LiveChatReplyTail.keepsInput("回答\n## 入力の扱い\n残さない\n## 入力の扱い\nメモとして残す"))
    // A model that ends the line with a full stop or sets it in bold still means it
    #expect(LiveChatReplyTail.keepsInput("回答\n## 入力の扱い\nメモとして残す。"))
    #expect(LiveChatReplyTail.keepsInput("回答\n## 入力の扱い\n**メモとして残す**"))
    #expect(LiveChatReplyTail.keepsInput("回答\n## 入力の扱い\n**メモとして残す**。"))

    #expect(!LiveChatReplyTail.keepsInput("回答\n## 入力の扱い\n残さない"))
    #expect(!LiveChatReplyTail.keepsInput("回答\n## 入力の扱い\n残さない。"))
    #expect(!LiveChatReplyTail.keepsInput("回答\n## 入力の扱い\nメモとして残す\n## 入力の扱い\n残さない"))
    #expect(!LiveChatReplyTail.keepsInput("回答。メモとして残す"))
    #expect(!LiveChatReplyTail.keepsInput("回答\n## 入力の扱い\n"))
    #expect(!LiveChatReplyTail.keepsInput("回答\n## 入力の扱い\n残さない\nメモとして残す"))
    #expect(!LiveChatReplyTail.keepsInput("回答\n## 入力の扱い\nメモとして残すかもしれない"))
}
