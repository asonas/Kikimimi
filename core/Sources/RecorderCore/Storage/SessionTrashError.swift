import Foundation

public enum SessionTrashError: Error, Sendable, Equatable, LocalizedError {
    case inUse
    /// The folder now holds a different session than the one the user chose
    case replaced
    case missing
    /// `exportedNote(of:)` is no longer what the confirmation showed: a note was exported since, or the shown one no longer passes
    case noteChanged
    case recordingNotMoved(noteMoved: Bool, reason: String)

    public var errorDescription: String? {
        switch self {
        case .inUse: "この録音は処理中のため、削除できません。録音、文字起こし、要約が終わってから、もう一度試してください"
        case .replaced: "録音のフォルダが入れ替わっています。一覧を確認してください"
        case .missing: "録音のフォルダが見つかりません。一覧を確認してください"
        case .noteChanged: "書き出したノートか論点マップが変わっていたため、何もゴミ箱に移していません。ゴミ箱に移す物を確かめて、もう一度押してください"
        case .recordingNotMoved(let noteMoved, let reason):
            (noteMoved ? "書き出したノートはゴミ箱に移しましたが、録音を移せませんでした: " : "録音をゴミ箱に移せませんでした: ") + reason
        }
    }
}
