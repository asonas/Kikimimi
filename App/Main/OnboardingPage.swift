import SwiftUI
import RecorderCore

/// The first-run page: the permissions and the microphone a recording needs, in the order the user does them.
struct OnboardingPage: View {
    let env: AppEnvironment
    @Environment(\.openSettings) private var openSettings
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.appearsActive) private var appearsActive
    @State private var devices: [InputDeviceInfo] = []
    @State private var level: MeterSample?
    @State private var previewing = false
    @State private var previewFailed = false
    @State private var devicesError: String?
    @State private var previewError: String?

    var body: some View {
        MainPage {
            VStack(alignment: .leading, spacing: 4) {
                Text("録音を始める準備").kikimimiText(.title)
                Text("最初に、音声の許可とマイクを確認します。")
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
            }
            VStack(spacing: 0) {
                row(1, title: "マイクへのアクセス", description: "自分の声を録音するために必要です。") {
                    MicrophonePermissionControl(env: env, requestLabel: "マイクを許可")
                }
                MainDivider()
                row(2, title: "画面収録へのアクセス", description: "相手のアプリの音声を取り込みます。映像は保存しません。") {
                    ScreenPermissionControl(env: env, requestLabel: "画面収録を許可")
                }
                MainDivider()
                row(3, title: "使用するマイク", description: "意図したマイクに声が届くか、メーターで確認します。") { microphoneControl }
                if case .use = micDevice, env.readiness.readiness.mic == .authorized {
                    LiveLevelMeter(channel: "マイクの入力", sample: level, expectedLive: previewing, failed: previewFailed, compact: true)
                        .padding(.bottom, 20)
                }
            }
            .padding(24).background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
            .buttonStyle(KikimimiButtonStyle.secondary)
            if let message = devicesError ?? previewError {
                Text(message).kikimimiText(.small).foregroundStyle(KikimimiColor.danger).textSelection(.enabled)
            }
            Text("あとから設定できること").kikimimiText(.heading)
            Text("文字起こしのモデル、カレンダー、要約とチャット、書き出し先は、録音の準備ができてから設定できます。")
                .kikimimiText(.body).foregroundStyle(KikimimiColor.secondary)
            HStack(spacing: 12) {
                if env.readiness.readiness.canRecord {
                    Button("録音を準備") { env.navigation.prepare() }
                        .buttonStyle(KikimimiButtonStyle.primary).disabled(env.recorder.phase.isCapturing || env.termination.requested)
                }
                Button("設定で確認する") { openSettings(.recording) }.buttonStyle(KikimimiButtonStyle.secondary)
            }
        }
        .task {
            await env.launched.value
            // The user is toggling System Settings, so permissions are read again every second.
            while !Task.isCancelled {
                do {
                    let next = try env.inputDevices()
                    if next != devices { devices = next }
                    devicesError = nil
                } catch { devicesError = "入力デバイスを取得できませんでした: \(error.localizedDescription)" }
                await env.readiness.refresh()
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
        .task(id: previewKey) { await preview() }
    }

    private var micDevice: MicResolution { env.readiness.readiness.micDevice }

    private var microphoneControl: some View {
        VStack(alignment: .trailing, spacing: 8) {
            MicrophoneDevicePicker(env: env, devices: devices, changed: { previewError = nil })
                .frame(minHeight: 40).fixedSize()
            if let device = channelPickerDevice {
                MicrophoneChannelPicker(env: env, device: device, changed: { previewError = nil })
                    .frame(minHeight: 40).fixedSize()
            }
            switch micDevice {
            case .use: StatusIndicator(text: "選択済み", tone: .ready, subject: "使用するマイク")
            case .deviceMissing, .channelOutOfRange:
                Text("接続と入力チャンネルを確認してください").kikimimiText(.small).foregroundStyle(KikimimiColor.warning)
            case .notChosen: EmptyView()
            }
        }
    }

    /// A single-channel microphone has nothing to choose, unless the saved channel no longer exists on it.
    private var channelPickerDevice: InputDeviceInfo? {
        switch micDevice {
        case .use(let device, _): device.inputChannels > 1 ? device : nil
        case .channelOutOfRange(let device, _): device
        case .notChosen, .deviceMissing: nil
        }
    }

    /// Wide enough, the control sits at the row's end as drawn in Figma. The detail column is narrower than that window,
    /// so the control then goes under the text.
    private func row<Control: View>(_ number: Int, title: String, description: String,
                                    @ViewBuilder control: () -> Control) -> some View {
        let heading = VStack(alignment: .leading, spacing: 4) {
            Text(title).kikimimiText(.heading)
            Text(description).kikimimiText(.small).foregroundStyle(KikimimiColor.secondary)
        }
        return HStack(alignment: .top, spacing: 20) {
            Text("\(number)").kikimimiText(.heading).foregroundStyle(KikimimiColor.secondary).frame(width: 24)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 20) {
                    heading.frame(maxWidth: .infinity, alignment: .leading)
                    control()
                }
                VStack(alignment: .leading, spacing: 12) {
                    heading
                    control()
                }
            }
        }
        .padding(.vertical, 20)
    }

    private struct PreviewKey: Equatable {
        let active: Bool
        let capturing: Bool
        let mic: MicAccess
        let device: MicResolution
    }
    private var previewKey: PreviewKey {
        PreviewKey(active: scenePhase == .active && appearsActive, capturing: env.recorder.phase.isCapturing,
                   mic: env.readiness.readiness.mic, device: micDevice)
    }

    private func preview() async {
        level = nil
        previewFailed = false
        previewing = false
        guard previewKey.active, !env.recorder.phase.isCapturing, env.readiness.readiness.mic == .authorized,
              case .use(let device, let channel) = micDevice else { return }
        previewError = nil
        previewing = true
        // A cancelled preview ends after its successor started; only the current one may clear this
        defer { if !Task.isCancelled { previewing = false } }
        do {
            for try await value in try await env.microphoneLevels(device: device, channel: channel) {
                guard !Task.isCancelled else { break }
                level = value
            }
        } catch is CancellationError {} catch {
            if !Task.isCancelled { previewFailed = true; previewError = "入力の確認に失敗しました: \(error.localizedDescription)" }
        }
    }
}
