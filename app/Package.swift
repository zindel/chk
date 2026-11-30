// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "chk",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "ChkCore", targets: ["ChkCore"]),
        .executable(name: "chk-cli", targets: ["chk-cli"]),
        .executable(name: "chk", targets: ["ChkApp"]),
        .executable(name: "chk-inference", targets: ["chk-inference"]),
    ],
    dependencies: [
        // Stage B runtime (MIT). Only the helper (`chk-inference`) and `chk-cli` link it, through `ChkGrammar`:
        // `ChkApp` and `ChkCore` do not.
        .package(url: "https://github.com/ml-explore/mlx-swift-lm", exact: "3.33.0"),
        // Tokenizer and chat template of the model directory (Apache-2.0).
        .package(url: "https://github.com/huggingface/swift-transformers", exact: "1.3.5"),
    ],
    targets: [
        // Pipeline, diff, history, eval log, settings model, relay protocol: shared, no UI.
        .target(name: "ChkCore"),
        // Accessibility + pasteboard + CGEvent text capture and replacement; every system call is behind
        // a small protocol so the orchestrator is tested with fakes. Swift 5 mode: AppKit/AX are not Sendable-clean.
        .target(name: "ChkTextIO", dependencies: ["ChkCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // XPC protocol, service object (idle exit) and the client; the executable below only hosts the listener.
        .target(name: "ChkInferenceXPC", dependencies: ["ChkCore"]),
        // Stage B: the grammar LLM on MLX. The only target besides chk-cli that links MLX.
        .target(
            name: "ChkGrammar",
            dependencies: [
                "ChkCore",
                .product(name: "MLXLLM", package: "mlx-swift-lm"),
                .product(name: "MLXLMCommon", package: "mlx-swift-lm"),
                .product(name: "Tokenizers", package: "swift-transformers"),
            ], swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(name: "chk-inference", dependencies: ["ChkInferenceXPC", "ChkCore", "ChkGrammar"]),
        // The glyph and the app icon, drawn from constant path data (AppKit only for NSImage).
        .target(name: "ChkIcon", swiftSettings: [.swiftLanguageMode(.v5)]),
        // The menu-bar app (AppKit + SwiftUI).
        .executableTarget(
            name: "ChkApp", dependencies: ["ChkCore", "ChkTextIO", "ChkInferenceXPC", "ChkIcon"]),
        .executableTarget(
            name: "chk-cli", dependencies: ["ChkCore", "ChkTextIO", "ChkGrammar"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // Fixtures/ is read by path (#filePath) here and by python/tests/test_own_evals.py.
        .testTarget(name: "ChkCoreTests", dependencies: ["ChkCore"], exclude: ["Fixtures"]),
        .testTarget(
            name: "ChkTextIOTests", dependencies: ["ChkTextIO", "ChkCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "ChkIconTests", dependencies: ["ChkIcon"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // Needs the model directories (skips without); loads MLX only in the tests that generate.
        .testTarget(
            name: "ChkGrammarTests", dependencies: ["ChkGrammar", "ChkCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "ChkInferenceXPCTests", dependencies: ["ChkInferenceXPC", "ChkCore"]),
    ]
)
