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

@Test func aSummaryNamesTheEarlierSummaryOnlyWhileItIsSent() {
    var on = settings(fetchesPages: false)
    on.includeEarlierSummary = true
    #expect(SendContents.phrase(.summary, on)
        == "文字起こし、収録中のメモ、入力したURL、用語集のうちこの録音に出てくる語とそのメモ、同じ予定の前回の要約（日付と題名つき）")
    #expect(!SendContents.phrase(.summary, settings(fetchesPages: false)).contains("前回"))
}

@Test(arguments: [true, false])
func aChatDoesNotSendTheEarlierSummaryWhateverTheSetting(on: Bool) {
    var value = settings(fetchesPages: true)
    value.includeEarlierSummary = on
    #expect(SendContents.phrase(.chat, value) == SendContents.phrase(.chat, settings(fetchesPages: true)))
}

private func settings(reader: ReferenceReader, fetchesPages: Bool = true) -> Settings {
    var value = settings(fetchesPages: fetchesPages)
    value.referenceReader = reader
    return value
}

@Test func readingDirectlyChangesNothingInWhatIsSent() {
    for purpose in [SendPurpose.summary, .chat] {
        #expect(SendContents.phrase(purpose, settings(reader: .direct)) == SendContents.phrase(purpose, settings(fetchesPages: true)))
        #expect(SendContents.readerNote(purpose, settings(reader: .direct)) == nil)
    }
}

@Test func aSummaryReadByClaudeCodeSendsADigestInsteadOfTheBody() {
    let phrase = SendContents.phrase(.summary, settings(reader: .claudeCode(.haiku)))
    #expect(phrase == "文字起こし、収録中のメモ、入力したURLとClaude Codeで読んだページの要約、用語集のうちこの録音に出てくる語とそのメモ")
    #expect(!phrase.contains("本文"))
}

@Test func aChatReadByClaudeCodeSendsADigestInsteadOfTheBody() {
    let phrase = SendContents.phrase(.chat, settings(reader: .claudeCode(.sonnet)))
    #expect(phrase.hasSuffix("質問に貼ったURLのページの要約"))
    #expect(!phrase.contains("本文"))
}

@Test(arguments: [SendPurpose.summary, .chat], ReferenceReader.choices.dropFirst())
func claudeCodeNamesAnthropicAsASecondDestinationAndKeepsTheRecordingToItself(_ purpose: SendPurpose, _ reader: ReferenceReader) throws {
    let note = try #require(SendContents.readerNote(purpose, settings(reader: reader)))
    #expect(note.contains("Anthropic"))
    #expect(note.contains("URL"))
    #expect(note.contains("録音の内容は送りません"))
}

@Test(arguments: [SendPurpose.summary, .chat], ReferenceReader.choices)
func withFetchingOffNoReaderSendsAnything(_ purpose: SendPurpose, _ reader: ReferenceReader) {
    let off = settings(reader: reader, fetchesPages: false)
    #expect(SendContents.readerNote(purpose, off) == nil)
    #expect(SendContents.phrase(purpose, off) == SendContents.phrase(purpose, settings(fetchesPages: false)))
}

// Agreeing to the chat during a recording sends the recording to Anthropic, so the note no longer says it does not
@Test(arguments: [SendPurpose.summary, .chat])
func onceTheLiveChatIsAgreedToClaudeCodeNoLongerKeepsTheRecordingToItself(_ purpose: SendPurpose) throws {
    var agreed = settings(reader: .claudeCode(.haiku))
    agreed.liveChatConsent = true
    let note = try #require(SendContents.readerNote(purpose, agreed))
    #expect(note.hasSuffix("録音中のチャットでは、録音の内容も送ります。"))
    #expect(!note.contains("録音の内容は送りません"))
}

@Test func theLiveChatNamesEverythingEachInputSends() {
    #expect(SendContents.liveChatPhrase(settings(reader: .direct))
        == "ここまでの文字起こし、ここまでの要点、収録中のメモとURL、チャットの入力と回答、入力に貼ったURLのページの本文")
    #expect(SendContents.liveChatPhrase(settings(reader: .claudeCode(.sonnet)))
        == "ここまでの文字起こし、ここまでの要点、収録中のメモとURL、チャットの入力と回答、入力に貼ったURLのページの要約")
    for reader in ReferenceReader.choices {
        #expect(SendContents.liveChatPhrase(settings(reader: reader, fetchesPages: false))
            == "ここまでの文字起こし、ここまでの要点、収録中のメモとURL、チャットの入力と回答")
    }
}
