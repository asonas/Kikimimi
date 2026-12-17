import AppKit
import RecorderCore
import SwiftUI

enum SettingsPane: String, CaseIterable, Identifiable {
    case recording, transcription, vocabulary, calendar, summary, export
    static let selectionKey = "settings.selectedPane"
    var id: String { rawValue }
    var title: String {
        switch self {
        case .recording: "録音"
        case .transcription: "文字起こし"
        case .vocabulary: "用語集"
        case .calendar: "カレンダー"
        case .summary: "要約とチャット"
        case .export: "書き出し"
        }
    }
    var symbol: String {
        switch self {
        case .recording: "mic"
        case .transcription: "text.quote"
        case .vocabulary: "book"
        case .calendar: "calendar"
        case .summary: "bubble.left.and.bubble.right"
        case .export: "square.and.arrow.up"
        }
    }
}

extension OpenSettingsAction {
    /// Select the pane before presenting so an existing window also follows a contextual link.
    func callAsFunction(_ pane: SettingsPane) {
        UserDefaults.standard.set(pane.rawValue, forKey: SettingsPane.selectionKey)
        self()
    }
}

struct SettingsView: View {
    let env: AppEnvironment
    @AppStorage(SettingsPane.selectionKey) private var selected: SettingsPane = .recording
    @State private var lastLoggedRows: String?

    var body: some View {
        TabView(selection: $selected) {
            ForEach(SettingsPane.allCases) { pane in
                Tab(value: pane) {
                    content(for: pane)
                } label: {
                    if pane == .recording, !env.readiness.readiness.canRecord {
                        Label(pane.title, systemImage: "exclamationmark.triangle")
                            .accessibilityLabel("録音、準備が必要です")
                    } else {
                        Label(pane.title, systemImage: pane.symbol)
                    }
                }
            }
        }
        .frame(minWidth: 680, minHeight: 480)
        .task {
            env.summaryCredentials.refresh()
            await env.chatGPT.refresh()
        }
        .task {
            await env.launched.value
            while !Task.isCancelled {
                await env.readiness.refresh()
                logRows()
                do { try await Task.sleep(for: .seconds(1)) } catch { break }
            }
        }
    }

    @ViewBuilder private func content(for pane: SettingsPane) -> some View {
        switch pane {
        case .recording: RecordingPane(env: env)
        case .transcription: TranscriptionPane(env: env)
        case .vocabulary: VocabularyPane(env: env)
        case .calendar: CalendarPane(env: env)
        case .summary: SummaryPane(env: env)
        case .export: ExportPane(env: env)
        }
    }

    private func logRows() {
        #if DEBUG
            let screen = env.readiness.readiness.screen
            let mic = env.readiness.readiness.mic
            let line =
                "SETUP screen=\(screen) microphone=\(mic) input=\(env.readiness.readiness.micDevice) model=\(env.transcription.status(of: env.settings.settings.afterModel)) variant=\(env.modelVariant) override=\(env.modelVariantOverridden) afterModel=\(env.settings.settings.afterModel.rawValue)"
            if line != lastLoggedRows {
                lastLoggedRows = line
                FileHandle.standardError.write(Data((line + "\n").utf8))
            }
        #endif
    }
}
