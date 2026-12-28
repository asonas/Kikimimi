import AppKit
import SwiftUI
import RecorderCore

@main
struct KikimimiApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var env: AppEnvironment
    @State private var updater: AppUpdater

    init() {
        let environment = AppEnvironment.live()
        _env = State(initialValue: environment)
        AppDelegate.environment = environment
        let updater = AppUpdater(isRecording: { if case .recording = environment.recorder.phase { true } else { false } })
        _updater = State(initialValue: updater)
        if !AppDelegate.isHeadless { updater.start() }
    }

    var body: some Scene {
        // Keep the menu scene first: windows open explicitly, so the main window is not shown at launch.
        MenuBarExtra { MenuView(env: env) } label: { LaunchIcon(env: env) }
            .menuBarExtraStyle(.window)
        Window("Kikimimi", id: "main") { MainWindowView(env: env) }
            .defaultSize(width: 920, height: 510 - MainWindowView.titleBarHeight)
            .windowStyle(.hiddenTitleBar)
            .windowToolbarStyle(.unified)
            .commands {
                CommandGroup(after: .appInfo) {
                    Button("アップデートを確認…") { updater.checkForUpdates() }.disabled(!updater.canCheckForUpdates)
                    LicensesCommand()
                }
            }
        Window("ライセンス", id: "licenses") { LicensesWindow() }
            .defaultSize(width: 1000, height: 700)
            .windowResizability(.contentMinSize)
            .restorationBehavior(.disabled)
            .commandsRemoved()
        Settings { SettingsView(env: env) }
            .defaultSize(width: 792, height: 680)
            .windowResizability(.contentMinSize)
        Window("録音中", id: "mini-recorder") { MiniRecorderView(env: env) }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 420, height: 680)
            .windowResizability(.contentMinSize)
        // Opened only from the recording window's card: restored at launch or from the Window menu it would have no
        // recording to show and close at once
        Window("論点マップ", id: "live-issue-map") { LiveIssueMapWindow(env: env) }
            .windowStyle(.hiddenTitleBar)
            .defaultSize(width: 968, height: 700)
            .windowResizability(.contentMinSize)
            .restorationBehavior(.disabled)
            .commandsRemoved()
    }
}

private struct LaunchIcon: View {
    let env: AppEnvironment
    @Environment(\.openWindow) private var openWindow
    @Environment(\.dismissWindow) private var dismissWindow
    private var status: AppStatus { env.status }
    var body: some View {
        Group {
            if !env.recordingPrompts.isEmpty {
                Text("録音しますか？")
                    .accessibilityLabel("Kikimimi、予定が始まりました。録音しますか？")
                    .help("予定と録音する音声を確認")
            } else {
                Image(systemName: symbol)
                    .renderingMode(.original)
                    .foregroundStyle(iconColor)
                    .overlay(alignment: .topTrailing) {
                        if case .recording(_, trackProblem: true) = status {
                            Circle().fill(.orange).frame(width: 6, height: 6).offset(x: 3, y: -2)
                        }
                    }
                    .accessibilityLabel("Kikimimi: \(status.description)")
                    .help(status.description)
            }
        }
        .onChange(of: env.settings.settings.calendarIDs, initial: true) { _, _ in refreshCalendar() }
        .onReceive(NotificationCenter.default.publisher(for: LiveCalendar.changedNotification)
            .receive(on: RunLoop.main)) { _ in refreshCalendar() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            refreshCalendar()
            env.refreshAgenda()
            Task { await env.readiness.refresh() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemClockDidChange)) { _ in refreshCalendar() }
        .onReceive(NotificationCenter.default.publisher(for: .NSCalendarDayChanged)) { _ in refreshCalendar() }
        .onReceive(NotificationCenter.default.publisher(for: .NSSystemTimeZoneDidChange)) { _ in refreshCalendar() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in
            refreshCalendar()
            env.refreshAgenda()
        }
        .onChange(of: env.calendar.prompts.events, initial: true) { _, events in
            if case .recording = env.recorder.phase {
                for event in events { env.calendar.dismissPrompt(event) }
            }
        }
        .onChange(of: env.recorder.phase) { old, new in
            if case .recording = new {
                for event in env.calendar.prompts.events { env.calendar.dismissPrompt(event) }
            }
            guard !AppDelegate.isHeadless else { return }
            if case .recording = old, case .recording = new { return }
            if case .recording = old { env.recorderWindows.recordingEnded() }
            if case .idle = new {
                env.calendar.browse(nil, in: .recording)
                env.refreshAgenda()
            }
        }
        .onChange(of: env.agenda.loaded, initial: true) { _, loaded in
            if loaded { env.navigation.initialize(env.agenda.value, active: env.activeRef) }
        }
        .task {
            guard !AppDelegate.isHeadless, AppDelegate.showMainWindow == nil else { return }
            AppDelegate.showMainWindow = {
                openWindow(id: "main")
                env.recorderWindows.frontMain()
                NSApp.activate(ignoringOtherApps: true)
            }
            env.recorderWindows.openMini = { openWindow(id: "mini-recorder") }
            env.recorderWindows.closeMini = { dismissWindow(id: "mini-recorder") }
            AppDelegate.showMainWindow?()
            await env.launched.value
            refreshCalendar()
            await env.agenda.refresh(from: env.store)
            #if DEBUG
            if ProcessInfo.processInfo.environment["IR_SHOW_SETUP"] == "1" { env.navigation.showSetup() }
            #endif
        }
    }

    private func refreshCalendar() {
        guard !AppDelegate.isHeadless else { return }
        env.calendar.refresh(calendars: env.settings.settings.calendarIDs)
    }

    private var symbol: String {
        switch status {
        case .recording: "record.circle.fill"
        case .preparing, .saving: "arrow.triangle.2.circlepath"
        case .transcribing: "text.bubble"
        case .needsAttention: "mic.badge.exclamationmark"
        case .idle: "waveform"
        }
    }
    private var iconColor: Color {
        switch status { case .recording: .red; case .needsAttention: .orange; default: .primary }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static var environment: AppEnvironment?
    static var showMainWindow: (() -> Void)?
    static var isHeadless: Bool {
        #if DEBUG
        if case .headless = launchMode { return true }
        #endif
        return false
    }
    static let launchMode: LaunchMode = {
        do { return try LaunchMode.parse(CommandLine.arguments) }
        catch {
            FileHandle.standardError.write(Data("HEADLESS FAILED: \(error)\n".utf8))
            exit(2)
        }
    }()
    private(set) var mode: LaunchMode = .normal

    func applicationWillFinishLaunching(_ notification: Notification) {
        mode = Self.launchMode
        NSApp.setActivationPolicy(Self.isHeadless ? .accessory : .regular)
        guard !mode.skipsSingleInstanceCheck, let bundleID = Bundle.main.bundleIdentifier else { return }
        if let other = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
            other.activate(options: [])
            NSApp.terminate(nil)
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        #if DEBUG
        if case .headless(let command) = mode {
            guard let environment = Self.environment else {
                FileHandle.standardError.write(Data("HEADLESS FAILED: missing app environment\n".utf8))
                exit(2)
            }
            Task { await HeadlessRunner.run(command, env: environment) }
            return
        }
        #endif
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let environment = Self.environment else { return .terminateNow }
        environment.termination.request(stop: {
            await environment.recorder.stopForQuit()
            // An input still being answered becomes a memo, and Claude Code ends with the app
            await environment.liveChat.end()
        }, reply: {
            // The Claude Code that reads a page is a program of its own: it would run on after the app has gone
            environment.cancelSending()
            sender.reply(toApplicationShouldTerminate: true)
        })
        return .terminateLater
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !Self.isHeadless { Self.showMainWindow?() }
        return false
    }
}
