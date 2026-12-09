import RecorderCore

enum ModelSpec {
    /// 32 encoder / 4 decoder layers, 128 mels (verified from the repo's config.json) = OpenAI large-v3-turbo.
    /// Passed to WhisperKit.download(variant:) whose glob `*<variant>/*` matches exactly this folder
    /// (the `_632MB` sibling does not match because the glob requires `turbo/`).
    static let defaultVariant = "openai_whisper-large-v3-v20240930_turbo"
    /// Folder is complete iff these exist and our marker was written after a successful download+prewarm.
    static let requiredEntries = ["AudioEncoder.mlmodelc", "MelSpectrogram.mlmodelc", "TextDecoder.mlmodelc",
                                  "TextDecoderContextPrefill.mlmodelc", "config.json", "generation_config.json"]
    /// No file sizes are pinned, as WhisperKit picks the files by a glob. Read from an installed copy: 1.64 GB, and
    /// the Core ML folders are used as downloaded, so the download and the disk take the same.
    static let size = ModelSize(downloadBytes: 1_640_000_000, diskBytes: 1_640_000_000)
    static let installMarker = "installed.json"
    /// Where `WhisperKit.download(variant:downloadBase:)` puts `variant` under the download base: HubApi's
    /// `models/<repo>/`, then the repo's folder for the variant, which has the variant's name.
    static func path(of variant: String) -> [String] { ["models", "argmaxinc", "whisperkit-coreml", variant] }
    /// Every folder that holds only the files of the variant in folder `name`: its own, and HubApi's cache under the repo,
    /// where the metadata and the partial files of an unfinished download go, named by the same relative paths. None for
    /// a name that is not one folder's: no variant's starts with a dot, and the cache's, `.cache`, does.
    static func folders(of name: String) -> [[String]] {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/") else { return [] }
        return [path(of: name), ["models", "argmaxinc", "whisperkit-coreml", ".cache", "huggingface", "download", name]]
    }
    static let tokenizerEntries = ["tokenizer.json", "tokenizer_config.json"]
}
