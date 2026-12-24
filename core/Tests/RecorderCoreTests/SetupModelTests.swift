import Foundation
import Testing
@testable import RecorderCore

@Test @MainActor func settingsPersistAndRecoverFromInvalidJSON() throws {
    let suite = "interview-recorder-tests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = SettingsStore(defaults: defaults)
    #expect(store.settings.mic == nil)
    store.settings.mic = .init(deviceUID: "uid", deviceName: "Mic", channel: 2)
    store.settings.screenCaptureRequested = true
    store.settings.language = "en"
    #expect(SettingsStore(defaults: defaults).settings == store.settings)
    defaults.set(Data("invalid json".utf8), forKey: "settings.v1")
    #expect(SettingsStore(defaults: defaults).settings == Settings())
}

@Test @MainActor func settingsSavedBeforeAutoFollowUpKeepEveryFieldAndStayOff() throws {
    let suite = "interview-recorder-tests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var saved = Settings()
    saved.mic = .init(deviceUID: "uid", deviceName: "Mic", channel: 2)
    saved.summaryConsent = true
    saved.exportFolder = "/Users/x/Notes"
    var json = try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
    json.removeValue(forKey: "autoSummarizeAndExport")
    defaults.set(try JSONSerialization.data(withJSONObject: json), forKey: "settings.v1")
    let loaded = SettingsStore(defaults: defaults).settings
    #expect(loaded == saved)
    #expect(!loaded.autoSummarizeAndExport)
}

private enum StoredSettingsKey: String, CaseIterable, Sendable {
    case mic
    case remote
    case language
    case separateVoices
    case screenCaptureRequested
    case recordingsRoot
    case calendarIDs
    case promptToRecordEvents
    case summaryModel
    case chatModel
    case summaryConsent
    case summaryProvider
    case exportFolder
    case autoSummarizeAndExport
    case fetchReferenceURLs
    case liveModel
    case afterModel
    case liveSummary
    case liveSummaryJudge
    case includeEarlierSummary
    case referenceReader
    case liveChat
    case liveChatConsent
    case liveChatModel
    case liveChatHost
    case liveChatTerminalModel = "liveChatHerdrModel"

    func reset(_ settings: inout Settings, saved: Settings) {
        switch self {
        case .mic: settings.mic = nil
        case .remote: settings.remote = nil
        case .language: settings.language = "ja"
        case .separateVoices: settings.separateVoices = false
        case .screenCaptureRequested: settings.screenCaptureRequested = false
        case .recordingsRoot: settings.recordingsRoot = nil
        case .calendarIDs: settings.calendarIDs = nil
        case .promptToRecordEvents: settings.promptToRecordEvents = true
        case .summaryModel: settings.summaryModel = "gpt-6.1-sol"
        case .chatModel: settings.chatModel = saved.summaryModel
        case .summaryConsent: settings.summaryConsent = false
        case .summaryProvider: settings.summaryProvider = .apiKey
        case .exportFolder: settings.exportFolder = nil
        case .autoSummarizeAndExport: settings.autoSummarizeAndExport = false
        case .fetchReferenceURLs: settings.fetchReferenceURLs = true
        case .liveModel: settings.liveModel = .model(.cohereNano)
        case .afterModel: settings.afterModel = .whisperTurbo
        case .liveSummary: settings.liveSummary = false
        case .liveSummaryJudge: settings.liveSummaryJudge = .jev
        case .includeEarlierSummary: settings.includeEarlierSummary = false
        case .referenceReader: settings.referenceReader = .direct
        case .liveChat: settings.liveChat = true
        case .liveChatConsent: settings.liveChatConsent = false
        case .liveChatModel: settings.liveChatModel = .sonnet
        case .liveChatHost: settings.liveChatHost = .headless
        case .liveChatTerminalModel: settings.liveChatTerminalModel = nil
        }
    }
}

private func nonDefaultSettings() -> Settings {
    var saved = Settings()
    saved.mic = .init(deviceUID: "uid", deviceName: "Mic", channel: 2)
    saved.remote = .app(bundleID: "example.meeting", name: "Meeting")
    saved.language = "en"
    saved.separateVoices = true
    saved.screenCaptureRequested = true
    saved.recordingsRoot = URL(fileURLWithPath: "/tmp/recordings")
    saved.calendarIDs = ["calendar"]
    saved.promptToRecordEvents = false
    saved.summaryModel = "summary-model"
    saved.chatModel = "chat-model"
    saved.summaryConsent = true
    saved.summaryProvider = .chatGPT
    saved.exportFolder = "/tmp/notes"
    saved.autoSummarizeAndExport = true
    saved.fetchReferenceURLs = false
    saved.liveModel = .model(.cohere2B)
    saved.afterModel = .whisperLargeV3
    saved.liveSummary = true
    saved.liveSummaryJudge = .decisions
    saved.includeEarlierSummary = true
    saved.referenceReader = .claudeCode(.opus)
    saved.liveChat = false
    saved.liveChatConsent = true
    saved.liveChatModel = .opus
    saved.liveChatHost = .rex
    saved.liveChatTerminalModel = "haiku"
    return saved
}

private func settingsJSON(_ saved: Settings) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: JSONEncoder().encode(saved)) as? [String: Any])
}

private func decodeSettingsJSON(_ json: [String: Any]) throws -> Settings {
    try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: json))
}

@Test @MainActor func anUnknownSummaryProviderKeepsTheMicAndConsentsAcrossAnotherSave() throws {
    let suite = "interview-recorder-tests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    var expected = nonDefaultSettings()
    var json = try settingsJSON(expected)
    json["summaryProvider"] = "future"
    defaults.set(try JSONSerialization.data(withJSONObject: json), forKey: SettingsStore.key)
    let store = SettingsStore(defaults: defaults)
    expected.summaryProvider = .apiKey
    #expect(store.settings == expected)
    store.settings.language = "fr"
    expected.language = "fr"
    #expect(SettingsStore(defaults: defaults).settings == expected)
}

@Test(arguments: StoredSettingsKey.allCases, ["wrongType", "missing", "null"])
private func anUnreadableSettingsItemResetsOnlyThatItem(key: StoredSettingsKey, corruption: String) throws {
    let saved = nonDefaultSettings()
    var json = try settingsJSON(saved)
    #expect(Set(StoredSettingsKey.allCases.map(\.rawValue)) == Set(json.keys).subtracting(["modelVariant"]))
    var expected = saved
    key.reset(&expected, saved: saved)
    switch corruption {
    case "missing":
        json.removeValue(forKey: key.rawValue)
        if key == .liveModel { expected.liveModel = .off }
    case "null":
        json[key.rawValue] = NSNull()
    default:
        json[key.rawValue] = ["unreadable": true]
    }
    #expect(try decodeSettingsJSON(json) == expected)
}

@Test(arguments: ["summaryConsent", "liveChatConsent", "autoSummarizeAndExport"], ["\"yes\"", "1", "null"])
func anUnreadableConsentIsFalseAndKeepsTheMic(key: String, value: String) throws {
    let saved = nonDefaultSettings()
    var json = try settingsJSON(saved)
    json[key] = try JSONSerialization.jsonObject(with: Data(value.utf8), options: .fragmentsAllowed)
    var expected = saved
    switch key {
    case "summaryConsent": expected.summaryConsent = false
    case "liveChatConsent": expected.liveChatConsent = false
    default: expected.autoSummarizeAndExport = false
    }
    #expect(try decodeSettingsJSON(json) == expected)
}

@Test(arguments: ["mic", "calendarIDs", "remote"])
func aPartlyUnreadableNestedItemIsDiscardedAndKeepsTheOtherSettings(key: String) throws {
    let saved = nonDefaultSettings()
    var json = try settingsJSON(saved)
    var expected = saved
    switch key {
    case "mic":
        var mic = try #require(json[key] as? [String: Any])
        mic["channel"] = "unreadable"
        json[key] = mic
        expected.mic = nil
    case "calendarIDs":
        json[key] = ["calendar", 1] as [Any]
        expected.calendarIDs = nil
    default:
        json[key] = ["future": [:]] as [String: [String: String]]
        expected.remote = nil
    }
    #expect(try decodeSettingsJSON(json) == expected)
}

@Test(arguments: ["[]", "null", "1", "\"settings\""])
func settingsStillRejectNonObjectJSON(json: String) {
    #expect(throws: (any Error).self) { try settings(json: json) }
}

private func settings(json: String) throws -> Settings { try JSONDecoder().decode(Settings.self, from: Data(json.utf8)) }

private let olderBlob = #""language":"ja","modelVariant":"openai_whisper-large-v3-v20240930_turbo","screenCaptureRequested":true"#

@Test @MainActor func withoutASettingsFileTheLiveModelIsNanoAndTheAfterModelWhisper() throws {
    let suite = "interview-recorder-tests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let loaded = SettingsStore(defaults: defaults).settings
    #expect(loaded.liveModel == .model(.cohereNano))
    #expect(loaded.afterModel == .whisperTurbo)
}

private let liveFromLegacyFlag: [(String, LiveModelChoice)] = [
    (#""liveTranscription":true,"#, .model(.cohereNano)),
    (#""liveTranscription":false,"#, .off),
    ("", .off),
    (#""liveTranscription":"yes","#, .off),
]

@Test(arguments: liveFromLegacyFlag)
func aBlobFromBeforePerRoleModelsDerivesTheLiveModelFromLiveTranscription(key: String, live: LiveModelChoice) throws {
    let loaded = try settings(json: "{\(key)\(olderBlob)}")
    #expect(loaded.liveModel == live)
    #expect(loaded.afterModel == .whisperTurbo)
}

@Test func offSurvivesASaveAndReloadInsteadOfFallingBackToNano() throws {
    var saved = Settings()
    saved.liveModel = .off
    saved.afterModel = .cohere2B
    let loaded = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(saved))
    #expect(loaded.liveModel == .off)
    #expect(loaded.afterModel == .cohere2B)
}

@Test(arguments: [#""liveTranscription":false,"#, ""])
func aModelThisBuildDoesNotKnowBecomesThatRolesDefaultAndKeepsTheOtherSettings(legacy: String) throws {
    let mic = #""mic":{"deviceUID":"uid","deviceName":"Mic","channel":2},"#
    let live = try settings(json: "{\(legacy)\(mic)\(olderBlob),\"liveModel\":\"future\"}")
    #expect(live.liveModel == .model(.cohereNano))
    #expect(live.afterModel == .whisperTurbo)
    #expect(live.mic?.deviceUID == "uid")
    let after = try settings(json: "{\(mic)\(olderBlob),\"liveModel\":\"off\",\"afterModel\":\"future\"}")
    #expect(after.afterModel == .whisperTurbo)
    #expect(after.liveModel == .off)
    #expect(after.mic?.deviceUID == "uid")
    #expect(after.screenCaptureRequested)
}

@Test func buildsFromBeforePerRoleModelsCanStillReadWhatThisBuildWrites() throws {
    struct OlderReader: Decodable { let language: String; let modelVariant: String; let screenCaptureRequested: Bool }
    let reader = try JSONDecoder().decode(OlderReader.self, from: JSONEncoder().encode(Settings()))
    #expect(!reader.modelVariant.isEmpty)
}

// The settings list the choices in this order, smallest model first.
@Test func theModelsAreListedNanoThen2BThenWhisper() {
    #expect(LiveModelChoice.allCases == [.off, .model(.cohereNano), .model(.cohere2B), .model(.whisperTurbo)])
}

// large-v3 is chosen for the after-recording role only, so the live choices leave it out while the model list has it.
@Test func largeV3ComesLastInTheModelListAndIsNotALiveChoice() {
    #expect(TranscriptionModel.allCases == [.cohereNano, .cohere2B, .whisperTurbo, .whisperLargeV3])
    #expect(!LiveModelChoice.allCases.contains(.model(.whisperLargeV3)))
    #expect(TranscriptionModel.allCases.filter { !$0.canTranscribeLive } == [.whisperLargeV3])
}

@Test func theAfterModelKeepsLargeV3AcrossASaveAndReload() throws {
    var saved = Settings()
    saved.afterModel = .whisperLargeV3
    let loaded = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(saved))
    #expect(loaded.afterModel == .whisperLargeV3)
}

// A model the live role cannot run is read like a name this build does not know: that role's default, and nothing else reset.
@Test func aLiveModelThatCannotRunLiveBecomesTheLiveDefaultAndKeepsTheOtherSettings() throws {
    let mic = #""mic":{"deviceUID":"uid","deviceName":"Mic","channel":2},"#
    let loaded = try settings(json: "{\(mic)\(olderBlob),\"liveModel\":\"whisperLargeV3\",\"afterModel\":\"whisperLargeV3\"}")
    #expect(loaded.liveModel == .model(.cohereNano))
    #expect(loaded.afterModel == .whisperLargeV3)
    #expect(loaded.mic?.deviceUID == "uid")
    #expect(loaded.screenCaptureRequested)
}

@Test func coherePromisesNoLanguageItCannotTranscribeAndNoAutoDetect() {
    #expect(TranscriptionModel.cohereNano.transcribes(language: "ja"))
    #expect(!TranscriptionModel.cohere2B.transcribes(language: "id"))
    #expect(!TranscriptionModel.cohere2B.transcribes(language: "auto"))
    #expect(TranscriptionModel.whisperTurbo.transcribes(language: "id"))
    #expect(TranscriptionModel.whisperLargeV3.transcribes(language: "id"))
}

@Test func autoFollowUpListsEveryMissingRequirementInOrder() {
    #expect(AutoFollowUpRequirement.missing(modelReady: true, providerReady: true, summaryModel: "gpt", exportFolder: "/n").isEmpty)
    #expect(AutoFollowUpRequirement.missing(modelReady: false, providerReady: false, summaryModel: " \n", exportFolder: nil)
            == [.transcriptionModel, .summaryProvider, .summaryModel, .exportFolder])
    #expect(AutoFollowUpRequirement.missing(modelReady: true, providerReady: false, summaryModel: "gpt", exportFolder: "/n")
            == [.summaryProvider])
    #expect(AutoFollowUpRequirement.missing(modelReady: true, providerReady: true, summaryModel: "gpt", exportFolder: nil)
            == [.exportFolder])
}

// PermissionProbe's synchronous methods may be called from any thread.
private final class SetupProbe: PermissionProbe, @unchecked Sendable {
    private let wait: @Sendable () async -> Void
    init(wait: @escaping @Sendable () async -> Void = {}) { self.wait = wait }
    private let lock = NSLock()
    private var granted = false
    private var probeCalls = 0
    private var requests = 0
    private var mic: MicAccess = .notDetermined
    func screenPreflight() -> Bool { lock.withLock { granted } }
    func screenProbe() async -> ScreenCaptureAccess.Probe {
        lock.withLock { probeCalls += 1 }
        await wait()
        return .failed(code: -42)
    }
    func requestScreen() { lock.withLock { requests += 1; granted = true } }
    func micStatus() -> MicAccess { lock.withLock { mic } }
    func requestMic() async -> Bool { lock.withLock { mic = .authorized }; return true }
    var counts: (Int, Int) { lock.withLock { (probeCalls, requests) } }
}

private struct EmptySetupDevices: InputDeviceCatalog {
    func inputDevices() throws -> [InputDeviceInfo] { [] }
}

@Test @MainActor func recordingPreflightWaitsForTheSharedPermissionProbe() async {
    let (gate, release) = AsyncStream<Void>.makeStream()
    let probe = SetupProbe { for await _ in gate {} }
    probe.requestScreen()
    let model = ReadinessModel(probe: probe, devices: EmptySetupDevices(), mic: { nil },
                               requestedScreenBefore: true, relaunch: {})
    let background = Task { await model.refresh() }
    while probe.counts.0 == 0 { await Task.yield() }
    Task { @MainActor in release.finish() }
    await model.refresh()
    #expect(model.readiness.screen == .grantedButFailing(code: -42))
    await background.value
    #expect(probe.counts.0 == 1)
}

@Test @MainActor func readinessRefreshNeverRequestsPermissionAndRelaunchIsExplicit() async {
    let probe = SetupProbe()
    var relaunches = 0
    let model = ReadinessModel(probe: probe, devices: EmptySetupDevices(), mic: { nil },
        requestedScreenBefore: false, relaunch: { relaunches += 1 })
    await model.refresh()
    #expect(model.readiness.screen == .notGranted(requestedBefore: false))
    #expect(probe.counts.0 == 0)
    #expect(probe.counts.1 == 0)
    model.relaunchApp()
    #expect(relaunches == 0)
    model.requestScreenCapture()
    #expect(probe.counts.1 == 1)
    #expect(relaunches == 0)
    await model.refresh()
    #expect(probe.counts.0 == 1)
    #expect(model.readiness.screen == .grantedNeedsRelaunch)
    #expect(model.readiness.micDevice == .notChosen)
    model.relaunchApp()
    #expect(relaunches == 1)
    await model.requestMicrophone()
    #expect(model.readiness.mic == .authorized)
}

@Test func aBlobFromBeforeTheChatStartsTheChatModelOnTheSummaryModel() throws {
    let loaded = try settings(json: #"{"summaryModel":"custom-model",\#(olderBlob)}"#)
    #expect(loaded.summaryModel == "custom-model")
    #expect(loaded.chatModel == "custom-model")
}

@Test func aBlobWithNeitherModelStartsBothOnTheDefault() throws {
    let loaded = try settings(json: "{\(olderBlob)}")
    #expect(loaded.summaryModel == "gpt-6.1-sol")
    #expect(loaded.chatModel == "gpt-6.1-sol")
}

@Test func aSavedChatModelSurvivesAReloadApartFromTheSummaryModel() throws {
    var saved = Settings()
    saved.summaryModel = "summary-model"
    saved.chatModel = "chat-model"
    let loaded = try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(saved))
    #expect(loaded.chatModel == "chat-model")
    #expect(loaded.summaryModel == "summary-model")
}

@Test @MainActor func theChatModelStartsOnTheSummaryModelOnceAndDoesNotFollowItAfter() throws {
    let suite = "interview-recorder-tests-\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    defaults.set(Data(#"{"summaryModel":"first-choice",\#(olderBlob)}"#.utf8), forKey: "settings.v1")
    let store = SettingsStore(defaults: defaults)
    #expect(store.settings.chatModel == "first-choice")
    store.settings.summaryModel = "second-choice"
    let reloaded = SettingsStore(defaults: defaults).settings
    #expect(reloaded.summaryModel == "second-choice")
    #expect(reloaded.chatModel == "first-choice")
}
