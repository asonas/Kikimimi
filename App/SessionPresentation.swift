import SwiftUI
import RecorderCore

enum SessionDate {
    static func formatted(_ date: Date, _ pattern: String, timeZone: TimeZone? = nil) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone ?? .current
        formatter.dateFormat = pattern
        return formatter.string(from: date)
    }
    static func day(_ date: Date) -> String { formatted(date, "M月d日") }
    static func detail(_ date: Date, timeZone: TimeZone? = nil) -> String { formatted(date, "yyyy年M月d日 HH:mm", timeZone: timeZone) }
    static func upcoming(start: Date, end: Date) -> String {
        let day = Calendar.current.isDateInToday(start) ? "今日" : day(start)
        let endPattern = Calendar.current.isDate(start, inSameDayAs: end) ? "HH:mm" : "M月d日 HH:mm"
        return "\(day)  \(formatted(start, "HH:mm"))–\(formatted(end, endPattern))"
    }
    static func duration(_ seconds: Double) -> String {
        let total = seconds.isFinite ? Int(max(0, seconds)) : 0
        return String(format: "%d分%02d秒", total / 60, total % 60)
    }
    static func range(start: Date, end: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = Calendar.current.isDate(start, inSameDayAs: end) ? "HH:mm" : "yyyy/MM/dd HH:mm"
        return "\(string(start))〜\(formatter.string(from: end))"
    }

    static func string(_ date: Date, timeZone: TimeZone? = nil) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ja_JP")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = timeZone ?? .current
        formatter.dateFormat = "yyyy/MM/dd HH:mm"
        return formatter.string(from: date)
    }
}

extension AppStatus {
    var description: String {
        switch self {
        case .recording(_, let problem): problem ? "録音中・入力を確認してください" : "録音中"
        case .preparing: "録音を準備しています"
        case .saving: "録音を保存しています"
        case .transcribing: "文字起こし中"
        case .needsAttention(let message): message
        case .idle: "録音できます"
        }
    }
}

extension Readiness {
    var setupMessage: String {
        let items: [String] = blockers.map { blocker in
            switch blocker {
            case .screenCapture(.grantedNeedsRelaunch): "Kikimimiの再起動"
            case .screenCapture(.grantedButFailing): "画面収録の許可の確認"
            case .screenCapture: "画面収録の許可"
            case .microphonePermission: "マイクの許可"
            case .micNotChosen: "マイクの選択"
            case .micMissing: "マイクの再接続"
            case .micChannelOutOfRange: "入力チャンネルの選択"
            }
        }
        return items.isEmpty ? "録音できます" : items.joined(separator: "、") + "が必要です。"
    }
}

extension TrackHealth {
    var isProblem: Bool {
        switch self { case .silent, .digitallySilent, .failed: true; default: false }
    }
    /// What the capture reported when the track stopped. Shown as it is, so a report can quote it.
    var failureReason: String? {
        if case .failed(let failure) = self { "\(failure.code.rawValue) / \(failure.message)" } else { nil }
    }
    var label: String {
        switch self {
        case .waitingForAudio: "音声待ち"
        case .live: "正常"
        case .silent: "無音"
        case .digitallySilent: "入力を確認してください"
        case .failed: "入力が停止しました"
        }
    }
}

extension SessionState {
    var needsAttention: Bool {
        switch self { case .needsFinalize, .unusable: true; default: false }
    }
    var label: String {
        switch self {
        case .capturing: "録音中"
        case .needsFinalize: "保存が未完了"
        case .readyToTranscribe: "文字起こし待ち"
        case .transcribed: "文字起こし済み"
        case .unusable: "録音を確認してください"
        }
    }
}

extension TranscriptionJobState {
    var isBusy: Bool {
        switch self { case .queued, .waiting, .running: true; case .failed, .done: false }
    }
    var label: String {
        switch self {
        case .queued: "文字起こし待ち"
        case .waiting(.recordingInProgress): "録音終了後に文字起こし"
        case .waiting(.modelNotReady): "モデルのダウンロード待ち"
        case .running(let fraction): "文字起こし中 \(Int(fraction * 100))%"
        case .failed(let message): "文字起こし失敗: \(message)"
        case .done: "文字起こし済み"
        }
    }
}
