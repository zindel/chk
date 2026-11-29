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
    targets: [
        // Pipeline, diff, history, eval log, settings model, relay protocol: shared, no UI.
        .target(name: "ChkCore"),
        // Accessibility + pasteboard + CGEvent text capture and replacement; every system call is behind
        // a small protocol so the orchestrator is tested with fakes. Swift 5 mode: AppKit/AX are not Sendable-clean.
        .target(name: "ChkTextIO", dependencies: ["ChkCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // XPC protocol, service object (idle exit) and the client; the executable below only hosts the listener.
        .target(name: "ChkInferenceXPC", dependencies: ["ChkCore"]),
        .executableTarget(name: "chk-inference", dependencies: ["ChkInferenceXPC", "ChkCore"]),
        // The glyph and the app icon, drawn from constant path data (AppKit only for NSImage).
        .target(name: "ChkIcon", swiftSettings: [.swiftLanguageMode(.v5)]),
        // The menu-bar app (AppKit + SwiftUI).
        .executableTarget(
            name: "ChkApp", dependencies: ["ChkCore", "ChkTextIO", "ChkInferenceXPC", "ChkIcon"]),
        .executableTarget(
            name: "chk-cli", dependencies: ["ChkCore", "ChkTextIO"], swiftSettings: [.swiftLanguageMode(.v5)]),
        // Fixtures/ is read by path (#filePath) here and by python/tests/test_own_evals.py.
        .testTarget(name: "ChkCoreTests", dependencies: ["ChkCore"], exclude: ["Fixtures"]),
        .testTarget(
            name: "ChkTextIOTests", dependencies: ["ChkTextIO", "ChkCore"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "ChkIconTests", dependencies: ["ChkIcon"], swiftSettings: [.swiftLanguageMode(.v5)]),
        .testTarget(name: "ChkInferenceXPCTests", dependencies: ["ChkInferenceXPC", "ChkCore"]),
    ]
)
