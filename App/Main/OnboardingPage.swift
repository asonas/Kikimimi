import SwiftUI
import RecorderCore

/// The first-run page: the permissions and the microphone a recording needs, in the order the user does them.
struct OnboardingPage: View {
    let env: AppEnvironment
    @Environment(\.openSettings) private var openSettings
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.appearsActive) private var appearsActive
    @State private var devices: [InputDeviceInfo] = []
    @State private var previewing = false
    @State private var devicesError: String?

    var body: some View {
        MainPage {
            VStack(alignment: .leading, spacing: 4) {
                Text("録音を始める準備").kikimimiText(.title)
                Text("最初に、音声の許可とマイクを確認します。")
                    .kikimimiText(.small).foregroundStyle(KikimimiColor.agendaSecondary)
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
                    Button(previewing ? "確認を終了" : "マイクの入力を確認") { previewing.toggle() }
                        .disabled(env.recordingUnavailable).padding(.bottom, 16)
                    if previewing {
                        MicrophonePreview(env: env, microphone: micDevice, compact: true)
                            .padding(.bottom, 20)
                    }
                }
            }
            .padding(24).background(KikimimiColor.paper, in: RoundedRectangle(cornerRadius: 8))
            .buttonStyle(KikimimiButtonStyle.secondary)
            if let message = devicesError {
                Text(message).kikimimiText(.small).foregroundStyle(KikimimiColor.danger).textSelection(.enabled)
            }
            Text("あとから設定できること").kikimimiText(.heading)
            Text("文字起こしのモデル、カレンダー、要約とチャット、書き出し先は、録音の準備ができてから設定できます。")
                .kikimimiText(.body).foregroundStyle(KikimimiColor.agendaSecondary)
            AgendaFlow(spacing: 12) {
                if env.readiness.readiness.canRecord {
                    Button("録音を準備") { env.navigation.prepare() }
                        .buttonStyle(KikimimiButtonStyle.primary).disabled(env.recordingUnavailable)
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
        .onChange(of: scenePhase) { _, phase in if phase != .active { previewing = false } }
        .onChange(of: appearsActive) { _, active in if !active { previewing = false } }
        .onChange(of: env.recordingUnavailable) { _, busy in if busy { previewing = false } }
        .onChange(of: env.readiness.readiness.mic) { _, _ in previewing = false }
        .onChange(of: micDevice) { _, _ in previewing = false }
        .onDisappear { previewing = false }
    }

    private var micDevice: MicResolution { env.readiness.readiness.micDevice }

    private var microphoneControl: some View {
        VStack(alignment: .trailing, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                MicrophoneDevicePicker(env: env, devices: devices, changed: { previewing = false })
                    .frame(minHeight: 40).fixedSize()
                MicrophoneDevicePicker(env: env, devices: devices, changed: { previewing = false })
                    .frame(minHeight: 40)
            }
            if let device = channelPickerDevice {
                ViewThatFits(in: .horizontal) {
                    MicrophoneChannelPicker(env: env, device: device, changed: { previewing = false })
                        .frame(minHeight: 40).fixedSize()
                    MicrophoneChannelPicker(env: env, device: device, changed: { previewing = false })
                        .frame(minHeight: 40)
                }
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
            Text(description).kikimimiText(.small).foregroundStyle(KikimimiColor.agendaSecondary)
        }
        return HStack(alignment: .top, spacing: 20) {
            Text("\(number)").kikimimiText(.heading).foregroundStyle(KikimimiColor.agendaSecondary).frame(width: 24)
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
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}
