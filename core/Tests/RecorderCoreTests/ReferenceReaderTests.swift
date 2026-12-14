import Foundation
import Testing
@testable import RecorderCore

@Test func aSettingsBlobWithoutAReaderReadsPagesDirectly() throws {
    let data = Data(#"{"language":"ja","modelVariant":"test","screenCaptureRequested":false}"#.utf8)
    #expect(try JSONDecoder().decode(Settings.self, from: data).referenceReader == .direct)
    #expect(Settings().referenceReader == .direct)
}

@Test(arguments: ReferenceReader.choices)
func theChosenReaderSurvivesASaveAndALoad(_ reader: ReferenceReader) throws {
    var settings = Settings()
    settings.referenceReader = reader
    #expect(try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(settings)).referenceReader == reader)
}

@Test func aReaderIsStoredAsOneString() throws {
    func stored(_ reader: ReferenceReader) throws -> String? {
        var settings = Settings()
        settings.referenceReader = reader
        let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any]
        return object?["referenceReader"] as? String
    }
    #expect(try stored(.direct) == "direct")
    #expect(try stored(.claudeCode(.sonnet)) == "claudeCode:sonnet")
}

@Test(arguments: [#""claudeCode:fable""#, #""somethingNew""#, "42", "null", #"{"kind":"claudeCode"}"#])
func aReaderThisBuildDoesNotKnowFallsBackWithoutResettingTheOtherSettings(_ stored: String) throws {
    let data = Data(#"{"language":"en","screenCaptureRequested":true,"summaryConsent":true,"referenceReader":\#(stored)}"#.utf8)
    let settings = try JSONDecoder().decode(Settings.self, from: data)
    #expect(settings.referenceReader == .direct)
    #expect(settings.language == "en")
    #expect(settings.summaryConsent)
}

@Test func theChoicesAreDirectThenEachModelInOrder() {
    #expect(ReferenceReader.choices == [.direct, .claudeCode(.haiku), .claudeCode(.sonnet), .claudeCode(.opus)])
    #expect(ReferenceReader.direct.claudeCodeModel == nil)
    #expect(ReferenceReader.claudeCode(.opus).claudeCodeModel == .opus)
}
