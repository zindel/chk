// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "chk",
    platforms: [.macOS("27.0")],
    products: [
        .library(name: "ChkCore", targets: ["ChkCore"]),
        .executable(name: "chk-cli", targets: ["chk-cli"]),
    ],
    targets: [
        // Pipeline, guardrails, chunker, prompt: shared, no UI (grows from Phase 1/2 on).
        .target(name: "ChkCore"),
        .executableTarget(name: "chk-cli", dependencies: ["ChkCore"]),
        .testTarget(name: "ChkCoreTests", dependencies: ["ChkCore"]),
    ]
)
