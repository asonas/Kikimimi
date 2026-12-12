import Testing
@testable import RecorderCore

private func settings(fetchesPages: Bool) -> Settings {
    var settings = Settings()
    settings.fetchReferenceURLs = fetchesPages
    return settings
}

@Test func aSummaryNamesTheVocabularyTermsItSendsAndKeepsTheRest() {
    #expect(SendContents.phrase(.summary, settings(fetchesPages: true))
        == "文字起こし、収録中のメモ、入力したURLと取得したページの本文、用語集のうちこの録音に出てくる語とそのメモ")
    #expect(SendContents.phrase(.summary, settings(fetchesPages: false))
        == "文字起こし、収録中のメモ、入力したURL、用語集のうちこの録音に出てくる語とそのメモ")
}

@Test(arguments: [true, false])
func aChatNamesEverythingItSends(fetchesPages: Bool) {
    let phrase = SendContents.phrase(.chat, settings(fetchesPages: fetchesPages))
    for sent in ["文字起こし", "要約", "メモ", "URL", "用語集", "質問と回答"] { #expect(phrase.contains(sent)) }
}

@Test func aChatNamesPageBodiesOnlyWhileTheyAreFetched() {
    #expect(SendContents.phrase(.chat, settings(fetchesPages: true)).contains("質問に貼ったURLのページの本文"))
    #expect(!SendContents.phrase(.chat, settings(fetchesPages: false)).contains("ページ"))
}
