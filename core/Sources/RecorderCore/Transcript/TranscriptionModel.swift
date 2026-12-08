import Foundation

/// A speech model the app installs and runs. The raw value is stored in settings: never rename a case.
public enum TranscriptionModel: String, Sendable, Codable, CaseIterable {
    /// Whisper large-v3-turbo through WhisperKit (Core ML).
    case whisperTurbo
    /// Cohere Transcribe 2 Nano (450M) through MLX.
    case cohereNano
    /// Cohere Transcribe 2 (2B) through MLX.
    case cohere2B
}

/// What the live role runs: no live transcript, or one model.
public enum LiveModelChoice: Sendable, Hashable, CaseIterable {
    case off
    case model(TranscriptionModel)

    /// "Off", then every model in `TranscriptionModel` order. Derived, so a new model shows up here by itself.
    public static var allCases: [LiveModelChoice] { [.off] + TranscriptionModel.allCases.map(LiveModelChoice.model) }
}
