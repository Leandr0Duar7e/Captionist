// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LSSKit",
    platforms: [.macOS("26.4")],
    products: [
        .library(name: "LSSCore", targets: ["LSSCore"]),
        .library(name: "LSSAudio", targets: ["LSSAudio"]),
        .library(name: "LSSSpeech", targets: ["LSSSpeech"]),
        .library(name: "LSSTranslation", targets: ["LSSTranslation"]),
        .library(name: "LSSModels", targets: ["LSSModels"]),
        .library(name: "LSSUI", targets: ["LSSUI"]),
        .library(name: "LSSRuntime", targets: ["LSSRuntime"]),
        .executable(name: "lss-diagnose", targets: ["lss-diagnose"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.32.3"),
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.32.3"),
        .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.3.5"),
    ],
    targets: [
        // Pure logic: no audio, ML or UI frameworks (D-12).
        .target(name: "LSSCore"),
        .target(name: "LSSModels", dependencies: ["LSSCore"]),
        .target(name: "LSSAudio", dependencies: ["LSSCore"]),
        .binaryTarget(name: "whisper", path: "Frameworks/whisper.xcframework"),
        .target(name: "LSSSpeech", dependencies: ["LSSCore", "LSSModels", "whisper"]),
        .target(
            name: "LSSTranslation",
            dependencies: [
                "LSSCore", "LSSModels",
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ]),
        .target(name: "LSSUI", dependencies: ["LSSCore"]),
        .target(name: "LSSRuntime", dependencies: ["LSSCore", "LSSAudio", "LSSSpeech", "LSSTranslation", "LSSModels"]),
        .executableTarget(
            name: "lss-diagnose",
            dependencies: [
                "LSSCore", "LSSAudio", "LSSSpeech", "LSSTranslation", "LSSModels", "LSSRuntime",
            ]),
        .testTarget(name: "LSSCoreTests", dependencies: ["LSSCore"]),
        .testTarget(name: "LSSAudioTests", dependencies: ["LSSAudio"]),
        .testTarget(name: "LSSModelsTests", dependencies: ["LSSModels"]),
        .testTarget(name: "LSSSpeechTests", dependencies: ["LSSSpeech"]),
        .testTarget(name: "LSSTranslationTests", dependencies: ["LSSTranslation"]),
    ]
)
