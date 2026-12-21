import SwiftUI
import RecorderCore

/// Chooses the microphone saved in settings. Shared by the recording settings and the recording preparation page.
struct MicrophoneDevicePicker: View {
    let env: AppEnvironment
    let devices: [InputDeviceInfo]
    var preparation: RecordingPreparation?
    var changed: () -> Void = {}
    private var mic: MicPreference? { preparation?.mic(in: env) ?? env.settings.settings.mic }

    var body: some View {
        Picker("マイク", selection: Binding(get: { mic?.deviceUID ?? "" }, set: { uid in
            let next = devices.first(where: { $0.uid == uid }).map {
                MicPreference(deviceUID: $0.uid, deviceName: $0.name, channel: nil)
            }
            if let preparation { preparation.microphone = next }
            else { env.settings.settings.mic = next }
            changed()
            Task { await env.readiness.refresh() }
        })) {
            Text("選択してください").tag("").disabled(preparation != nil)
            if let choice = mic, !devices.contains(where: { $0.uid == choice.deviceUID }) {
                Text("\(choice.deviceName)（未接続）").tag(choice.deviceUID)
            }
            ForEach(devices, id: \.uid) { Text($0.name).tag($0.uid) }
        }
        .pickerStyle(.menu).labelsHidden()
    }
}

struct MicrophoneChannelPicker: View {
    let env: AppEnvironment
    let device: InputDeviceInfo
    var preparation: RecordingPreparation?
    var changed: () -> Void = {}

    var body: some View {
        let mic = preparation?.mic(in: env) ?? env.settings.settings.mic
        Picker("入力チャンネル", selection: Binding(get: { mic?.channel ?? 0 }, set: { value in
            if let preparation {
                preparation.microphone = mic
                preparation.microphone?.channel = value == 0 ? nil : value
            } else { env.settings.settings.mic?.channel = value == 0 ? nil : value }
            changed()
            Task { await env.readiness.refresh() }
        })) {
            Text("全チャンネル（ミックス）").tag(0)
            ForEach(1...max(device.inputChannels, 1), id: \.self) { Text("INPUT \($0)").tag($0) }
        }
        .pickerStyle(.menu).labelsHidden()
    }
}
