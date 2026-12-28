import AppKit
import Foundation
import Security
import RecorderCore

@MainActor enum MenuFixture {
    static var row: Agenda.Row.ID?
    static var manual = false
}
nonisolated(unsafe) var fixtureState = ""

@MainActor enum AppDelegate {
    static let isHeadless = true
    static let launchMode = LaunchMode.normal
    static var showMainWindow: (() -> Void)?
}
nonisolated(unsafe) var keychainReads = 0
func SecItemCopyMatching(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus {
    keychainReads += 1
    return errSecItemNotFound
}
func SecItemAdd(_ query: CFDictionary, _ result: UnsafeMutablePointer<CFTypeRef?>?) -> OSStatus { errSecItemNotFound }
func SecItemUpdate(_ query: CFDictionary, _ attributes: CFDictionary) -> OSStatus { errSecItemNotFound }
func SecItemDelete(_ query: CFDictionary) -> OSStatus { errSecItemNotFound }

let fixtureMic = InputDeviceInfo(uid: "fixture", name: "MacBook Proのマイク", inputChannels: 1, isSystemDefault: true)
let fixturePreference = MicPreference(deviceUID: "fixture", deviceName: "MacBook Proのマイク", channel: nil)
struct FakeDevices: InputDeviceCatalog {
    func inputDevices() throws -> [InputDeviceInfo] { [fixtureMic] }
}
struct FakePermissions: PermissionProbe {
    func screenPreflight() -> Bool { !["permission-missing", "onboarding"].contains(fixtureState) }
    func screenProbe() async -> ScreenCaptureAccess.Probe { .succeeded }
    func requestScreen() {}
    func micStatus() -> MicAccess { screenPreflight() ? .authorized : .denied }
    func requestMic() async -> Bool { true }
}
struct FakeRunning: RunningCapture {
    let events: AsyncStream<CaptureEvent>
    let continuation: AsyncStream<CaptureEvent>.Continuation
    init() {
        let pair = AsyncStream<CaptureEvent>.makeStream()
        events = pair.stream
        continuation = pair.continuation
        continuation.yield(.level(.me, peakDBFS: -12))
        continuation.yield(.level(.remote, peakDBFS: -18))
        continuation.yield(.meter(.me, peakDBFS: -12))
        continuation.yield(.meter(.remote, peakDBFS: -18))
        let sink = continuation
        let failed = fixtureState == "track-failed"
        Task {
            if failed { sink.yield(.trackFailed(.remote, .init(code: .streamStopped, message: "相手の音声が途切れました"))) }
            while !Task.isCancelled {
                if case .terminated = sink.yield(.meter(.me, peakDBFS: -15)) { break }
                sink.yield(.meter(.remote, peakDBFS: -21))
                sink.yield(.level(.me, peakDBFS: -15))
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }
    func stop() async -> PerTrack<ClockDiagnostics> { continuation.finish(); return .init() }
}
struct FakeBackend: CaptureBackend {
    func runningRemoteCandidates() async throws -> [RemoteSource] { [.app(bundleID: "com.google.Chrome", name: "Google Chrome")] }
    func start(_ plan: CapturePlan) async throws -> any RunningCapture {
        if fixtureState.contains("start-failed") { throw CocoaError(.fileReadUnknown) }
        for track in Track.allCases {
            try await plan.willWriteFirstSample(track, 100)
            try Data([0]).write(to: plan.folder.spool(track))
        }
        return FakeRunning()
    }
}
struct FakeFinalizer: AudioFinalizer {
    func finalize(_ folder: SessionFolder, clockTolerance: Double) async throws -> FinalizedAudio {
        if fixtureState == "saving" { try await Task.sleep(for: .seconds(3600)) }
        var tracks = PerTrack<TrackAudio>()
        for track in Track.allCases {
            try Data([0]).write(to: folder.audio(track))
            try? FileManager.default.removeItem(at: folder.spool(track))
            tracks[track] = .init(file: folder.audio(track).lastPathComponent, sampleRate: 16000, frames: 16000 * 90, peakDBFS: -12)
        }
        return .init(tracks: tracks)
    }
}
enum LiveAudio {
    static func devices() -> any InputDeviceCatalog { FakeDevices() }
    static func permissions() -> any PermissionProbe { FakePermissions() }
    static func backend() -> any CaptureBackend { FakeBackend() }
    static func finalizer() -> any AudioFinalizer { FakeFinalizer() }
    static func microphoneLevels(device: InputDeviceInfo, channel: Int?) async throws -> AsyncThrowingStream<MeterSample, any Error> {
        AsyncThrowingStream { $0.yield(.init(dbFS: -18, at: ProcessInfo.processInfo.systemUptime)) }
    }
}
@MainActor final class LiveCalendar: CalendarSource {
    static let changedNotification = Notification.Name("FixtureCalendarChanged")
    var items: [CalendarEvent]
    init() {
        let now = Date()
        items = [CalendarEvent(id: "winter", title: "冬号の編集会議", start: now.addingTimeInterval(120), end: now.addingTimeInterval(2820), calendarID: "edit", calendarTitle: "編集部カレンダー", meetingURL: URL(string: "https://meet.google.com/abc-defg-hij"), notes: "駅前朝市の取材を振り返り、冬号の特集ページの構成を決めます。写真の選定、初稿の担当と締め切りも確認しましょう。", attendees: ["佐藤", "田中", "鈴木", "高橋"]), CalendarEvent(id: "town", title: "商店街の広報打ち合わせ", start: now.addingTimeInterval(9120), end: now.addingTimeInterval(12720), calendarID: "edit", calendarTitle: "編集部", meetingURL: URL(string: "https://zoom.us/j/123456789"))]
        let tomorrow = Calendar.current.date(byAdding: .day, value: 1, to: now)!
        let start = Calendar.current.date(bySettingHour: 10, minute: 30, second: 0, of: tomorrow)!
        items.append(.init(id: "photos", title: "取材写真のセレクト", start: start, end: start.addingTimeInterval(1800), calendarID: "edit", calendarTitle: "編集部", meetingURL: nil))
        if fixtureState.hasPrefix("long-title") || fixtureState == "prompt" {
            let start = now.addingTimeInterval(fixtureState == "prompt" ? -30 : 120)
            items[0] = .init(id: "winter", title: fixtureState == "prompt" ? "冬号の編集会議" : "商店街の広報打ち合わせと来春の朝市の出店者説明会の準備", start: start, end: start.addingTimeInterval(2700), calendarID: "edit", calendarTitle: "編集部カレンダー", meetingURL: URL(string: "https://meet.google.com/abc-defg-hij"))
        }
    }
    func access() -> CalendarAccess { .authorized }
    func requestAccess() async -> CalendarAccess { .authorized }
    func calendars() -> [CalendarInfo] { [.init(id: "edit", title: "編集部カレンダー", source: "Fixture")] }
    func events(from: Date, to: Date) -> [CalendarEvent] { items.filter { $0.end > from && $0.start < to } }
}
