import RecorderCore
import Testing
@testable import RecorderSummary

private func proposal(_ term: String, _ heard: [String] = [], note: String? = nil) -> VocabularyProposal {
    VocabularyProposal(term: term, heard: heard, note: note)
}

private let reply = """
    来週の金曜に決めます [00:00:03]。

    ## 用語集への追加候補
    - 「ききみみ」「キキミミ」→「Kikimimi」：製品名
    - 「あそなす」→「asonas」
    - 「WhisperKit」：音声認識のライブラリ名
    """

@Test func theSectionAtTheEndBecomesProposalsAndTheAnswerIsWhatComesBeforeIt() {
    let (answer, proposals) = ChatReplyParser.split(reply)
    #expect(answer == "来週の金曜に決めます [00:00:03]。")
    #expect(proposals == [proposal("Kikimimi", ["ききみみ", "キキミミ"], note: "製品名"), proposal("asonas", ["あそなす"]),
                          proposal("WhisperKit", note: "音声認識のライブラリ名")])
}

@Test func withoutTheSectionTheWholeTextIsTheAnswer() {
    let text = "## 決まった事\n- 来週の金曜に決める\n"
    #expect(ChatReplyParser.split(text) == (text, []))
}

@Test func aHeadingAfterTheSectionMeansItWasNotTheSection() {
    let text = reply + "\n\n## 補足\n予算は未定です"
    #expect(ChatReplyParser.split(text) == (text, []))
    // A later heading of the same name is the section
    let twice = "回答\n\(ChatReplyParser.heading)\n- 「ききみみ」→「Kikimimi」\n\n\(ChatReplyParser.heading)\n- 「あそなす」→「asonas」"
    #expect(ChatReplyParser.split(twice) == ("回答\n\(ChatReplyParser.heading)\n- 「ききみみ」→「Kikimimi」", [proposal("asonas", ["あそなす"])]))
}

@Test func aSectionCutShortKeepsItsCompleteLines() {
    let (answer, proposals) = ChatReplyParser.split("回答\n\n## 用語集への追加候補\n- 「あそなす」→「asonas」\n- 「ききみみ」→「Kiki")
    #expect(answer == "回答")
    #expect(proposals == [proposal("asonas", ["あそなす"])])
    #expect(ChatReplyParser.split("回答\n## 用語集への追加候補") == ("回答", []))
}

@Test func linesThatBreakTheGrammarOrALimitAreDropped() {
    let long = String(repeating: "あ", count: 65)
    let section = [
        "ききみみ → Kikimimi",                          // no quotes
        "- 「き」→「Kikimimi」",                           // a heard form of 1 character
        "- 「ききみみ」「き」→「Kikimimi」",                   // one bad heard form drops the line, not only that form
        "- 「Kikimimi」→「Kikimimi」",                     // heard equals the term
        "- 「\(long)」→「Kikimimi」",
        "- 「ききみみ」→「\(long)」",
        "- 「」→「Kikimimi」",
        "- 「ききみみ」→ Kikimimi",
        "以上です。",
        "- 「アソナス」→「asonas」",
    ]
    let (answer, proposals) = ChatReplyParser.split("回答\n\(ChatReplyParser.heading)\n" + section.joined(separator: "\n"))
    #expect(answer == "回答")
    #expect(proposals == [proposal("asonas", ["アソナス"])])
}

@Test func spacingLineEndsAndSeparatorsAModelMayAddAreAccepted() {
    let section = [
        "  - 「ききみみ」、「キキミミ」 → 「Kikimimi」 : 製品名  \r",
        "- 「 あそなす 」「あそなす」→「asonas」：",
        "- 「WhisperKit」",
    ]
    let (answer, proposals) = ChatReplyParser.split("回答\r\n \(ChatReplyParser.heading) \r\n" + section.joined(separator: "\n"))
    #expect(answer == "回答")
    #expect(proposals == [proposal("Kikimimi", ["ききみみ", "キキミミ"], note: "製品名"), proposal("asonas", ["あそなす"]),
                          proposal("WhisperKit")])
}

@Test func atMostFiveProposalsAndNoTermOrHeardFormTwice() {
    let section = [
        "- 「ききみみ」→「Kikimimi」",
        "- 「キキミミ」→「Kikimimi」",       // the same term again
        "- 「ききみみ」→「KikiMimi」",       // a heard form already proposed
        "- 「あそなす」→「asonas」",
        "- 「こひあ」→「Cohere」",
        "- 「えむえるえっくす」→「MLX」",
        "- 「ほいすぱー」→「Whisper」",
        "- 「じぇぶ」→「Jev」",
    ]
    let (_, proposals) = ChatReplyParser.split("回答\n\(ChatReplyParser.heading)\n" + section.joined(separator: "\n"))
    #expect(proposals.map(\.term) == ["Kikimimi", "asonas", "Cohere", "MLX", "Whisper"])
}

@Test func whileStreamingTheSectionAndAnythingThatCouldStartItAreHeldBack() {
    for text in ["回答\n", "回答\n#", "回答\n##", "回答\n## ", "回答\n## 用語", "回答\n## 用語集への追加候補",
                 "回答\n\n## 用語集への追加候補\n- 「きき", "回答\n## 用語集への追加候補\n- 「ききみみ」→「Kikimimi」\n"] {
        #expect(ChatReplyParser.visible(streaming: text) == "回答", "\(text)")
    }
    // Once a line can no longer be the heading, it shows
    #expect(ChatReplyParser.visible(streaming: "回答\n## 決") == "回答\n## 決")
    #expect(ChatReplyParser.visible(streaming: "回答\n- 項目") == "回答\n- 項目")
}

@Test func everyStreamedPrefixShowsOnlyTheStartOfTheFinalAnswer() {
    let final = ChatReplyParser.split(reply).answer
    var prefix = ""
    for character in reply {
        prefix.append(character)
        let shown = ChatReplyParser.visible(streaming: prefix)
        #expect(final.hasPrefix(shown), "\(prefix)")
        #expect(!shown.contains("用語集"), "\(prefix)")
    }
}
