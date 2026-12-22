import Foundation
import Observation
import RecorderCore

/// The main window, a prompt and the menu share edits only for the same occurrence.
@MainActor @Observable
final class RecordingPreparation {
    var title: String?
    var microphone: MicPreference?
    var sourceID: String?
    var error: String?

    func mic(in env: AppEnvironment) -> MicPreference? { microphone ?? env.settings.settings.mic }

    func source(for event: CalendarEvent?, in env: AppEnvironment) -> RemoteSource? {
        let candidates = env.inputs.candidates
        let id = EventRemoteApp.select(meetingURL: event?.meetingURL, candidateBundleIDs: candidates.map(\.selectionID),
                                       savedID: env.settings.settings.remote?.selectionID, manualID: sourceID)
        return candidates.first { $0.selectionID == id }
    }

    func readiness(in env: AppEnvironment) -> Readiness {
        var result = env.readiness.readiness
        result.micDevice = .resolve(mic(in: env), available: env.inputs.devices)
        return result
    }
}

@MainActor @Observable
final class RecordingInputs {
    private(set) var devices: [InputDeviceInfo] = []
    private(set) var candidates: [RemoteSource] = []
    private(set) var devicesError: String?
    private(set) var candidatesError: String?
    var startingMic: MicPreference?
    var starting: Bool { startingMic != nil }
    private var manual = RecordingPreparation()
    @ObservationIgnored private var drafts: [String: RecordingPreparation] = [:]
    @ObservationIgnored private var observers = 0
    @ObservationIgnored private var polling: Task<Void, Never>?
    @ObservationIgnored var preview: Task<Void, Never>?

    func draft(for event: CalendarEvent?) -> RecordingPreparation {
        guard let event else { return manual }
        if let draft = drafts[event.id] { return draft }
        let draft = RecordingPreparation()
        drafts[event.id] = draft
        return draft
    }

    func clear(_ event: CalendarEvent?) {
        if let event { drafts[event.id] = nil }
        else { manual = RecordingPreparation() }
    }

    /// A single device query loop, including when the menu covers a visible preparation page.
    func observe(_ env: AppEnvironment) {
        observers += 1
        guard polling == nil else { return }
        polling = Task {
            await env.launched.value
            await env.readiness.refresh()
            while !Task.isCancelled {
                if !env.recordingUnavailable {
                    do {
                        let next = try env.inputDevices()
                        if next != devices { devices = next; await env.readiness.refresh() }
                        devicesError = nil
                    } catch {
                        devices = []
                        devicesError = "マイクを取得できませんでした。接続を確認してください。"
                    }
                    if env.readiness.readiness.screen == .ready {
                        do {
                            let next = try await env.remoteCandidates()
                            guard !Task.isCancelled else { return }
                            if candidates != next { candidates = next }
                            candidatesError = nil
                        } catch {
                            guard !Task.isCancelled else { return }
                            candidates = []
                            candidatesError = "音声アプリを取得できません。再試行しています。"
                        }
                    } else if !candidates.isEmpty { candidates = [] }
                }
                do { try await Task.sleep(for: .seconds(1)) } catch { return }
            }
        }
    }

    func stopObserving() {
        observers -= 1
        if observers == 0 {
            polling?.cancel()
            polling = nil
        }
    }
}

extension StartError {
    var preparationMessage: String {
        switch self {
        case .notReady: "録音の準備ができていません。入力元とアクセス許可を確認してください。"
        case .micMissing(let mic): "\(mic.deviceName)が見つかりません。接続するか、マイクを選び直してください。"
        case .micChannelOutOfRange(let device, _, _): "\(device)の入力チャンネルを選び直してください。"
        case .remoteAppNotRunning(let name): "\(name)が終了しました。相手の音声を選び直してください。"
        case .companyEmpty: "会社名を入力してください。"
        case .alreadyActive: "別の録音が進行中です。録音の終了後に開始してください。"
        case .insufficientDisk: "録音には5 GB以上の空き容量が必要です。"
        case .storage: "録音の保存先を準備できませんでした。保存先に書き込めるか確認してください。"
        case .captureFailed: "音声の取得を開始できませんでした。マイクの接続と録音するアプリ、アクセス許可を確認してください。"
        }
    }
}

extension RemoteSource {
    var selectionID: String {
        switch self { case .app(let id, _): id; case .allSystemAudio: "all-system-audio" }
    }
    var label: String {
        switch self { case .app(_, let name): name; case .allSystemAudio: "全システム音" }
    }
}
