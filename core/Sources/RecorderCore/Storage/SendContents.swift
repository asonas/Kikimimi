/// What a request to the provider is for. One agreement to send (`Settings.summaryConsent`) covers every purpose.
public enum SendPurpose: Sendable, Equatable {
    case summary, chat
}

/// The one place that says what each purpose sends. The agreement sheet, the line under the buttons and the settings
/// pane all read it, so what they promise cannot drift apart.
public enum SendContents {
    /// Audio is never sent, so the phrase does not mention it. URLs go even when fetching is off; page bodies only when on.
    public static func phrase(_ purpose: SendPurpose, fetchesPages: Bool) -> String {
        switch purpose {
        case .summary:
            fetchesPages ? "文字起こし、収録中のメモ、入力したURLと取得したページの本文" : "文字起こし、収録中のメモ、入力したURL"
        case .chat:
            // A chat sends no page bodies yet: the pages of a recording's URLs are read only by a summary.
            "文字起こし、要約、収録中のメモ、入力したURL、チャットの質問と回答"
        }
    }
}
