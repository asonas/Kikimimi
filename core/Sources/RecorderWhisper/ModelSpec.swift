import RecorderCore
import WhisperKit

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
    /// The repo folder `name` under the download base, where `WhisperKit.download(variant:downloadBase:)` puts files:
    /// HubApi's `models/<repo>/`, then the folder `folderName(of:)` gives for the variant.
    static func path(of name: String) -> [String] { ["models", "argmaxinc", "whisperkit-coreml", name] }
    /// The repo's folder `WhisperKit.download(variant:)` uses for `variant`, or nil when only the repo's listing can say.
    /// WhisperKit takes the folders whose names end with the variant, and when there are several the one with `openai` in
    /// it: `large-v3` is `openai_whisper-large-v3`, never `distil-whisper_distil-large-v3`. A name with its prefix is the
    /// folder's own, and WhisperKit's bare names are openai's. Any other bare name may be a distil folder's.
    static func folderName(of variant: String) -> String? {
        if variant.hasPrefix("openai_whisper-") || variant.hasPrefix("distil-whisper_") { return variant }
        return ModelVariant.allCases.contains { $0.description == variant } ? "openai_whisper-\(variant)" : nil
    }
    /// Every folder that holds only the files of the variant in folder `name`: its own, and HubApi's cache under the repo,
    /// where the metadata and the partial files of an unfinished download go, named by the same relative paths. None for
    /// a name that is not one folder's: no variant's starts with a dot, and the cache's, `.cache`, does.
    static func folders(of name: String) -> [[String]] {
        guard !name.isEmpty, !name.hasPrefix("."), !name.contains("/") else { return [] }
        return [path(of: name), ["models", "argmaxinc", "whisperkit-coreml", ".cache", "huggingface", "download", name]]
    }
    static let tokenizerEntries = ["tokenizer.json", "tokenizer_config.json"]
}

/// What tells one Whisper model of the app from another. Every Whisper model shares the one download base, so the
/// tokenizer and WhisperKit's folders under it; each has its own install marker.
struct WhisperModelSpec: Sendable {
    let variant: String
    /// The file under the base that records the install and names the variant. Its status reads only its own marker and its
    /// removal deletes only its own, so installing or removing one model never changes what another reads as installed.
    let marker: String
    let requiredEntries: [String]
    let size: ModelSize

    /// large-v3-turbo, or the variant a debug build overrides it with. Its marker is the one builds from before large-v3
    /// write and read.
    static func turbo(variant: String = ModelSpec.defaultVariant) -> Self {
        Self(variant: variant, marker: ModelSpec.installMarker, requiredEntries: ModelSpec.requiredEntries, size: ModelSpec.size)
    }

    /// large-v3, not turbo: 32 decoder layers where turbo has 4. The repo folder is `openai_whisper-large-v3` and no other
    /// folder in it ends with that name, so WhisperKit's glob `*<variant>/*` picks only this one. It has no
    /// `TextDecoderContextPrefill.mlmodelc`, and WhisperKit 1.1.1 never loads one. The bytes are the folder's file sizes,
    /// summed from the repo's listing (3,090,319,899).
    static let largeV3 = Self(
        variant: "openai_whisper-large-v3", marker: "installed-large-v3.json",
        requiredEntries: ModelSpec.requiredEntries.filter { $0 != "TextDecoderContextPrefill.mlmodelc" },
        size: ModelSize(downloadBytes: 3_090_319_899, diskBytes: 3_090_319_899))
}
