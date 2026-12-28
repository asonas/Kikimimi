import AppKit
import SwiftUI
import RecorderCore
import Observation

let expectedDefaultSize = CGSize(width: 920, height: 510)
let expectedMinimumSize = CGSize(width: 640, height: 510)
var renderFailures = 0

@MainActor func makeEnvironment(_ root: URL) async -> AppEnvironment {
    let settings = SettingsStore()
    settings.settings.mic = fixturePreference
    settings.settings.remote = .app(bundleID: "com.google.Chrome", name: "Google Chrome")
    settings.settings.promptToRecordEvents = fixtureState == "prompt"
    let store = SessionStore(root: root)
    let vocabulary = VocabularyStore(file: root.appendingPathComponent("vocabulary.json"))
    let inputs = RecordingInputs()
    let readiness = ReadinessModel(probe: FakePermissions(), devices: FakeDevices(), mic: { fixturePreference }, requestedScreenBefore: true, relaunch: {})
    await readiness.refresh()
    let voices = SpeakerSeparation(separator: FakeSeparator(), enabled: { false })
    let engines = TranscriptionEngines { _ in FakeEngine() }
    let transcription = TranscriptionService(store: store, engines: engines, liveModel: { .off }, afterModel: { .whisperTurbo }, language: { "ja" })
    let live = LiveTranscription(store: store, language: { "ja" })
    let bridge = LiveSummaryBridge()
    let summary = LiveSummary(store: store, summarizer: { bridge.make() })
    let chatBridge = LiveChatBridge()
    let chat = LiveChat(store: store, agent: { nil }, keep: { _, _ in false })
    let recorder = RecordingController(.init(store: store, backend: FakeBackend(), devices: FakeDevices(), finalizer: SessionFinalizer(store: store, audio: FakeFinalizer()), app: .init(version: "fixture", build: "0", os: "fixture")), readiness: { readiness.readiness }, mic: { fixturePreference }, hooks: .transcribing(with: transcription))
    let env = AppEnvironment(settings: settings, store: store, vocabulary: vocabulary, readiness: readiness, inputs: inputs, recorder: recorder, transcription: transcription, voices: voices, live: live, liveSummary: summary, bridge: bridge, liveChat: chat, chatBridge: chatBridge, launched: Task {}, modelVariant: "fixture", modelVariantOverridden: false, recovery: RecoveredSessions())
    env.calendar = CalendarModel(source: LiveCalendar(), agenda: env.agenda)
    env.calendar.refresh(calendars: nil)
    do { try await seedHistory(store) }
    catch { print("FAIL history fixture: \(error)"); renderFailures += 1 }
    await env.agenda.refresh(from: store)
    return env
}

@MainActor func render(_ view: some View, name: String, size: CGSize, dark: Bool, out: URL, env: AppEnvironment) async throws {
    let menu = name.hasPrefix("menu-")
    let hosting: NSView
    let window: NSWindow
    if menu {
        let host = NSHostingView(rootView: view.environment(\.colorScheme, dark ? .dark : .light))
        host.sizingOptions = [.intrinsicContentSize]
        window = NSWindow(contentRect: CGRect(origin: CGPoint(x: -10000, y: -10000), size: size), styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        hosting = host
        window.orderBack(nil)
        var previous = CGSize.zero
        for _ in 0..<12 {
            host.layoutSubtreeIfNeeded()
            let fit = host.fittingSize
            if fit.width > 0 && fit.height > 0 { window.setContentSize(fit) }
            try await Task.sleep(for: .milliseconds(50))
            if fit == previous { break }
            previous = fit
        }
    } else {
        RenderStage.shared.environment = env
        RenderStage.shared.dark = dark
        RenderStage.shared.revision += 1
        try await Task.sleep(for: .milliseconds(50))
        guard let main = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" }) ?? NSApp.windows.first(where: { $0.title == "Kikimimi" }), let content = main.contentView else { throw CocoaError(.fileReadUnknown) }
        window = main
        hosting = content
        window.setFrame(CGRect(origin: CGPoint(x: -10000, y: -10000), size: size), display: true)
        window.orderBack(nil)
        var previous = CGSize.zero
        for _ in 0..<12 {
            hosting.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(50))
            if window.frame.size == previous { break }
            previous = window.frame.size
        }
        let correct = window.frame.size == size
        print("\(correct ? "ok   " : "FAIL ")\(name): window size \(window.frame.size), requested \(size)")
        if !correct { renderFailures += 1 }
    }
    window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
    var settled = 0
    var previousContent = ""
    for _ in 0..<12 {
        hosting.layoutSubtreeIfNeeded()
        let content = "\(window.frame.size)|\(hosting.fittingSize)|\(env.inputs.devices.count)|\(env.inputs.candidates.count)|\(env.live.lines.count)|\(env.live.state)"
        settled = content == previousContent ? settled + 1 : 0
        if settled >= 3 { break }
        previousContent = content
        try await Task.sleep(for: .milliseconds(50))
    }
    print("safeArea \(name): top=\(hosting.safeAreaInsets.top)")
    hosting.layoutSubtreeIfNeeded()
    func inspect(_ element: Any, depth: Int = 0) {
        guard depth < 30, let node = element as? NSAccessibilityProtocol else { return }
        if let label = node.accessibilityLabel(), ["録音を開始", "録音を停止"].contains(label) {
            let frame = node.accessibilityFrame()
            let center = window.convertPoint(fromScreen: CGPoint(x: frame.midX, y: frame.midY))
            let local = hosting.convert(center, from: nil)
            let visible = window.frame.contains(frame) && hosting.hitTest(local) != nil
            print("\(visible ? "ok   " : "FAIL ")\(name): \(label) frame and hitTest")
            if !visible { renderFailures += 1 }
        }
        for child in node.accessibilityChildren() ?? [] { inspect(child, depth: depth + 1) }
    }
    inspect(hosting)
    let surface = hosting.superview ?? hosting
    let bounds = surface.bounds
    guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: Int(bounds.width * 2), pixelsHigh: Int(bounds.height * 2), bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0) else { throw CocoaError(.fileWriteUnknown) }
    bitmap.size = bounds.size
    surface.cacheDisplay(in: bounds, to: bitmap)
    guard let data = bitmap.representation(using: .png, properties: [:]) else { throw CocoaError(.fileWriteUnknown) }
    try data.write(to: out.appendingPathComponent(name + ".png"))
    await checkButton(bitmap, hosting: hosting, window: window, env: env, name: name, dark: dark)
    print("ok   \(name)")
    if menu { window.close() }
}

@MainActor func configured(_ state: String, root: URL) async -> AppEnvironment {
    fixtureState = state
    MenuFixture.row = nil; MenuFixture.manual = false
    let env = await makeEnvironment(root.appendingPathComponent(UUID().uuidString))
    let event = env.agenda.event("winter")
    if state.hasPrefix("manual") { env.navigation.prepare(); MenuFixture.manual = true }
    else if !["timeline", "empty", "onboarding", "prompt"].contains(state), let event { env.navigation.showEvent(event, reveal: true); MenuFixture.row = .event(event.id) }
    if state.hasPrefix("document-"), let session = env.agenda.sessions.first(where: { $0.title == "駅前朝市の運営者インタビュー" }) {
        env.navigation.showSession(session.ref)
        let tabs: [String: SessionDocumentTab] = ["document-summary": .summary, "document-transcript": .transcript, "document-notes": .notes, "document-chat": .chat]
        env.navigation.select(tabs[state]!, for: session.id)
    }
    if state.contains("start-failed") {
        env.inputs.observe(env)
        try? await Task.sleep(for: .milliseconds(300))
        env.startRecording(event: state.hasPrefix("manual") ? nil : event, origin: .main)
        try? await Task.sleep(for: .milliseconds(300))
    }
    if state.hasSuffix("-live") || state.hasSuffix("-saved") || ["saving", "track-failed", "other-while-live", "live-off"].contains(state) {
        do {
            let event = state.hasPrefix("manual") || state == "live-off" ? nil : event
            try await env.recorder.start(.init(title: event?.title ?? "予定なしで録音", remote: .app(bundleID: "com.google.Chrome", name: "Google Chrome"), event: event.map(SessionEvent.init)))
            if case .recording(let recording) = env.recorder.phase {
                MenuFixture.row = nil
                MenuFixture.manual = false
                env.agenda.started(recording, event: event, title: event?.title ?? "予定なしで録音")
                env.navigation.showSession(recording.ref)
                if state != "live-off" {
                    let sink = env.live.begin(recording.ref, transcriber: FakeLiveTranscriber())
                    for track in Track.allCases {
                        let value: Float = track == .me ? 0.4 : 0.2
                        sink.deliver(.init(track: track, trackSeconds: 0, samples: Array(repeating: value, count: 16000) + Array(repeating: 0, count: 16000)))
                    }
                }
                if state.hasSuffix("-saved") { await env.recorder.stop(); await env.agenda.refresh(from: env.store) }
                if state == "saving" { Task { await env.recorder.stop() }; try? await Task.sleep(for: .milliseconds(100)) }
                if state == "other-while-live", let other = env.agenda.event("town") { env.navigation.showEvent(other, reveal: true) }
            }
        } catch { print("FAIL start: \(error)"); renderFailures += 1 }
    }

    return env
}
@MainActor @Observable final class RenderStage {
    static let shared = RenderStage()
    var environment: AppEnvironment?
    var dark = false
    var revision = 0
}

struct RenderApp: App {
    @NSApplicationDelegateAdaptor(RenderDelegate.self) private var delegate
    var body: some Scene {
        Window("Kikimimi", id: "main") {
            Group {
                if let env = RenderStage.shared.environment {
                    MainWindowView(env: env).id(RenderStage.shared.revision)
                } else {
                    Color.clear
                }
            }
            .environment(\.colorScheme, RenderStage.shared.dark ? .dark : .light)
        }
        .defaultSize(width: renderDefaultSize.width, height: renderDefaultSize.height)
        .windowStyle(.hiddenTitleBar)
        .windowToolbarStyle(.unified)
        .restorationBehavior(.disabled)
    }
}

@MainActor final class RenderDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        Task { @MainActor in
            func openMain(_ menu: NSMenu) -> Bool {
                for (index, item) in menu.items.enumerated() {
                    if item.title == "Kikimimi", item.action != nil {
                        menu.performActionForItem(at: index)
                        return true
                    }
                    if let submenu = item.submenu, openMain(submenu) { return true }
                }
                return false
            }
            if let menu = NSApp.mainMenu { _ = openMain(menu) }
            _ = NSApp.delegate?.applicationOpenUntitledFile?(NSApp)
            _ = NSApp.delegate?.applicationShouldHandleReopen?(NSApp, hasVisibleWindows: false)
            for _ in 0..<20 {
                if NSApp.windows.contains(where: { $0.contentView != nil && $0.styleMask.contains(.titled) }) { break }
                try? await Task.sleep(for: .milliseconds(50))
            }
            print("scene windows: \(NSApp.windows.map { ($0.title, $0.identifier?.rawValue ?? "nil") })")
            if let window = NSApp.windows.first(where: { $0.contentView != nil && $0.styleMask.contains(.titled) }) {
                window.identifier = NSUserInterfaceItemIdentifier("main")
                window.setFrameOrigin(CGPoint(x: -10000, y: -10000))
                window.orderBack(nil)
                let env = await configured("empty", root: temporary)
                RenderStage.shared.environment = env
                try? await Task.sleep(for: .milliseconds(100))
                print("window default \(window.frame.size), production \(renderDefaultSize)")
                if window.frame.size != expectedDefaultSize { print("FAIL window default"); renderFailures += 1 }
                window.setFrame(CGRect(x: -10000, y: -10000, width: 300, height: 300), display: true)
                try? await Task.sleep(for: .milliseconds(100))
                print("window minimum \(window.frame.size), contentMinSize \(window.contentMinSize)")
                if window.frame.size != expectedMinimumSize { print("FAIL window minimum"); renderFailures += 1 }
            } else { print("FAIL main Window scene missing"); exit(1) }
            await runRendering()
        }
    }
}

let out = URL(fileURLWithPath: CommandLine.arguments[1])
let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("render-timeline-" + UUID().uuidString)
let daySeconds = Date().timeIntervalSince(Calendar.current.startOfDay(for: Date()))
guard daySeconds > 16080 && daySeconds < 86400 - 13000 else {
    print("FAIL fixture times cross a day boundary; render between 04:28 and 20:23")
    exit(1)
}
try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
@MainActor func runRendering() async {
    var failures = 0
    let states = ["event-prepare", "manual-prepare", "event-live", "manual-live", "event-saved", "manual-saved", "document-summary", "document-transcript", "document-notes", "document-chat", "onboarding", "empty", "long-title", "saving", "start-failed", "manual-start-failed", "permission-missing", "track-failed", "other-while-live", "long-title-live", "long-title-saved", "live-off", "timeline", "prompt"]
    let selected = ProcessInfo.processInfo.environment["TIMELINE_STATES"]?.split(separator: ",").map(String.init)
    for state in states where selected == nil || selected!.contains(state) {
      for dark in [false, true] {
            do {
                let scheme = dark ? "dark" : "light"
                if !state.hasPrefix("document-") && !["onboarding", "empty", "other-while-live", "live-off"].contains(state) { let env = await configured(state, root: temporary); try await render(MenuView(env: env), name: "menu-\(state)-\(scheme)", size: CGSize(width: 400, height: 900), dark: dark, out: out, env: env) }
                if state != "timeline" {
                    let basic = ["event-prepare", "manual-prepare", "event-live", "manual-live", "event-saved", "manual-saved"].contains(state)
                    let widths = ProcessInfo.processInfo.environment["TIMELINE_WIDTHS"]?.split(separator: ",").compactMap { Int($0) } ?? (basic ? [640, 800, 920, 1100] : [640, 920])
                    for width in widths { let env = await configured(state, root: temporary); try await render(MainWindowView(env: env), name: "main-\(state)-\(width)-\(scheme)", size: CGSize(width: width, height: 510), dark: dark, out: out, env: env) }
                }
            } catch { print("FAIL render: \(error)"); failures += 1 }
        }
    }
    if keychainReads == 0 { print("FAIL keychain fake was not called"); failures += 1 }
    try? FileManager.default.removeItem(at: temporary)
    UserDefaults.standard.removePersistentDomain(forName: "as.ason.Kikimimi.render-timeline")
    exit(failures + renderFailures == 0 ? 0 : 1)
}
RenderApp.main()
