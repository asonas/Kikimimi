import Testing
@testable import RecorderCore

@Test func aSummaryNamesTheVocabularyTermsItSendsAndKeepsTheRest() {
    #expect(SendContents.phrase(.summary, fetchesPages: true)
        == "文字起こし、収録中のメモ、入力したURLと取得したページの本文、用語集のうちこの録音に出てくる語とそのメモ")
    #expect(SendContents.phrase(.summary, fetchesPages: false)
        == "文字起こし、収録中のメモ、入力したURL、用語集のうちこの録音に出てくる語とそのメモ")
}

@Test(arguments: [true, false])
func aChatNamesEverythingItSends(fetchesPages: Bool) {
    let phrase = SendContents.phrase(.chat, fetchesPages: fetchesPages)
    for sent in ["文字起こし", "要約", "メモ", "URL", "用語集", "質問と回答"] { #expect(phrase.contains(sent)) }
}

@Test func aChatNamesPageBodiesOnlyWhileTheyAreFetched() {
    #expect(SendContents.phrase(.chat, fetchesPages: true).contains("質問に貼ったURLのページの本文"))
    #expect(!SendContents.phrase(.chat, fetchesPages: false).contains("ページ"))
}
