import Testing
@testable import RecorderCore

@Test func aSummaryPromisesWhatTheUserAgreedToBeforeChatExisted() {
    #expect(SendContents.phrase(.summary, fetchesPages: true) == "文字起こし、収録中のメモ、入力したURLと取得したページの本文")
    #expect(SendContents.phrase(.summary, fetchesPages: false) == "文字起こし、収録中のメモ、入力したURL")
}

@Test(arguments: [true, false])
func aChatNamesEverythingItSendsAndNoPageBodies(fetchesPages: Bool) {
    let phrase = SendContents.phrase(.chat, fetchesPages: fetchesPages)
    for sent in ["文字起こし", "要約", "メモ", "URL", "質問と回答"] { #expect(phrase.contains(sent)) }
    #expect(!phrase.contains("ページ"))
}
