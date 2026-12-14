/// What a request to the provider is for. One agreement to send (`Settings.summaryConsent`) covers every purpose.
public enum SendPurpose: Sendable, Equatable {
    case summary, chat
}

/// The one place that says what each purpose sends. The agreement sheet, the line under the buttons and the settings
/// pane all read it, so what they promise cannot drift apart. It reads the settings that decide what goes out, so a
/// caller cannot name one purpose's setting and forget another's.
public enum SendContents {
    /// Audio is never sent, so the phrase does not mention it. URLs go even when fetching is off; page bodies only when on,
    /// and in a chat those are the pages of the links in a question. Read by Claude Code, a page goes as its digest.
    public static func phrase(_ purpose: SendPurpose, _ settings: Settings) -> String {
        let fetchesPages = settings.fetchReferenceURLs
        let digest = fetchesPages && settings.referenceReader != .direct
        return switch purpose {
        case .summary:
            (fetchesPages ? "文字起こし、収録中のメモ、入力したURLと\(digest ? "Claude Codeで読んだページの要約" : "取得したページの本文")、用語集のうちこの録音に出てくる語とそのメモ"
                          : "文字起こし、収録中のメモ、入力したURL、用語集のうちこの録音に出てくる語とそのメモ")
                // Another recording's content: it leaves only while the user has asked for it, and the one sentence says so
                + (settings.includeEarlierSummary ? "、同じ予定の前回の要約（日付と題名つき）" : "")
        case .chat:
            // The pages of a recording's URLs are read only by a summary; a chat reads those of the links in its questions.
            fetchesPages ? "文字起こし、要約、収録中のメモ、入力したURL、用語集のうちこの録音に出てくる語とそのメモ、チャットの質問と回答、質問に貼ったURLのページの\(digest ? "要約" : "本文")"
                         : "文字起こし、要約、収録中のメモ、入力したURL、用語集のうちこの録音に出てくる語とそのメモ、チャットの質問と回答"
        }
    }

    /// The sentence for a second destination: Claude Code reads the page, so the URL and the page go to Anthropic, which
    /// the line about the provider cannot say. nil while the pages are read on this Mac or not read at all.
    public static func readerNote(_ purpose: SendPurpose, _ settings: Settings) -> String? {
        guard settings.fetchReferenceURLs, settings.referenceReader != .direct else { return nil }
        let urls = switch purpose {
        case .summary: "入力したURL"
        case .chat: "質問に貼ったURL"
        }
        return "\(urls)のページを読むため、URLとページの内容をClaude Code経由でAnthropicへ送ります。録音の内容は送りません。"
    }
}
