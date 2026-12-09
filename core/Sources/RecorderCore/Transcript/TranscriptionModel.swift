import Foundation

/// A speech model the app installs and runs. The raw value is stored in settings: never rename a case. The settings list
/// the cases in this order.
public enum TranscriptionModel: String, Sendable, Codable, CaseIterable {
    /// Cohere Transcribe 2 Nano (450M) through MLX.
    case cohereNano
    /// Cohere Transcribe 2 (2B) through MLX.
    case cohere2B
    /// Whisper large-v3-turbo through WhisperKit (Core ML).
    case whisperTurbo

    /// Whether the model can transcribe `language`. The app's language is always an explicit code, never auto-detected.
    /// Cohere's list is `prompt_slots.language` of both models' processor_config.json at the pinned revision; the engine
    /// still rejects any other code when it loads.
    public func transcribes(language: String) -> Bool {
        switch self {
        case .whisperTurbo: true
        case .cohereNano, .cohere2B: Self.cohereLanguages.contains(language)
        }
    }

    private static let cohereLanguages: Set<String> = ["ar", "de", "el", "en", "es", "fr", "it", "ja", "ko", "nl", "pl", "pt", "vi", "zh"]
}

/// What the live role runs: no live transcript, or one model. Stored as one string, "off" or a model's raw value, so a
/// stored "off" is never mistaken for the missing key of a build from before per-role models.
public enum LiveModelChoice: Sendable, Hashable, CaseIterable, Codable {
    case off
    case model(TranscriptionModel)

    /// "Off", then every model in `TranscriptionModel` order. Derived, so a new model shows up here by itself.
    public static var allCases: [LiveModelChoice] { [.off] + TranscriptionModel.allCases.map(LiveModelChoice.model) }

    private static let offValue = "off"

    /// Throws on a string this build does not know. `Settings` turns that into the role's default.
    public init(from decoder: any Decoder) throws {
        let value = try decoder.singleValueContainer().decode(String.self)
        if value == Self.offValue { self = .off }
        else if let model = TranscriptionModel(rawValue: value) { self = .model(model) }
        else { throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown live model \(value)")) }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .off: try container.encode(Self.offValue)
        case .model(let model): try container.encode(model.rawValue)
        }
    }
}
