// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "VoiceCheck",
    platforms: [.macOS(.v15)],
    dependencies: [.package(url: "https://github.com/argmaxinc/WhisperKit", exact: "1.1.1")],
    targets: [
        .target(name: "RecorderCore"),
        .target(name: "RecorderWhisper", dependencies: [
            "RecorderCore",
            .product(name: "WhisperKit", package: "WhisperKit"),
            .product(name: "SpeakerKit", package: "WhisperKit"),
        ]),
        .executableTarget(name: "voice-check", dependencies: ["RecorderCore", "RecorderWhisper"]),
    ],
    swiftLanguageModes: [.v6]
)
