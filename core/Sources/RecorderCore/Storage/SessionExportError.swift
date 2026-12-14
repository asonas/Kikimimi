import Foundation

public enum SessionExportError: Error, Sendable, Equatable, LocalizedError {
    case folderMissing
    case noteChanged(path: String)
    case metadataFailed(path: String)

    public var errorDescription: String? {
        switch self {
        case .noteChanged: "前回の書き出し後に変更されたか、変更の有無を確認できないノートです。元のノートは残っています。"
        case .folderMissing: "書き出し先のフォルダが見つかりません。設定で選び直してください"
        case .metadataFailed(let path): "\(path) に書き出しましたが、書き出し履歴を保存できませんでした"
        }
    }
}
