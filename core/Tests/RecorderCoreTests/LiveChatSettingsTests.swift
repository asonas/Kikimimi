import Foundation
import Testing
@testable import RecorderCore

@Test func aSettingsBlobFromBeforeTheLiveChatOffersItWithoutConsentAndKeepsTheRest() throws {
    let data = Data(#"{"language":"en","screenCaptureRequested":true,"summaryConsent":true,"referenceReader":"claudeCode:haiku"}"#.utf8)
    let settings = try JSONDecoder().decode(Settings.self, from: data)

    #expect(settings.liveChat)
    #expect(!settings.liveChatConsent)
    #expect(settings.liveChatModel == .sonnet)
    #expect(settings.language == "en")
    #expect(settings.summaryConsent)
    #expect(settings.referenceReader == .claudeCode(.haiku))
}

@Test func theLiveChatSettingsSurviveASaveAndALoad() throws {
    var settings = Settings()
    settings.liveChat = false
    settings.liveChatConsent = true
    settings.liveChatModel = .opus

    #expect(try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings)) == settings)
}

@Test(arguments: [#""fable""#, "42", "null"])
func aLiveChatModelThisBuildDoesNotKnowFallsBackWithoutResettingTheOtherSettings(_ stored: String) throws {
    let data = Data(#"{"language":"en","screenCaptureRequested":true,"liveChatConsent":true,"liveChatModel":\#(stored)}"#.utf8)
    let settings = try JSONDecoder().decode(Settings.self, from: data)

    #expect(settings.liveChatModel == .sonnet)
    #expect(settings.liveChatConsent)
    #expect(settings.language == "en")
}
