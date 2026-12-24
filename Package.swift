// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "Glider",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .executable(name: "Glider", targets: ["Glider"])
    ],
    dependencies: [
        // Upstream sindresorhus/KeyboardShortcuts v2.4.0 vendored locally with #Preview blocks guarded
        // so builds succeed using Apple CommandLineTools (without requiring full Xcode.app).
        .package(path: "Packages/KeyboardShortcuts"),
        // CoreML (ANE) + Misaki G2P subset of https://github.com/mweinbach/kokoro-swift
        // vendored locally because upstream references a local Misaki package (disallowed in remote SPM)
        // and mlx-swift (which requires Xcode's Metal compiler).
        .package(path: "Packages/Kokoro"),
        // Sparkle 2.11.1 native macOS auto-updater (vendored XCFramework for reliable offline builds)
        .package(path: "Packages/Sparkle")
    ],
    targets: [
        .executableTarget(
            name: "Glider",
            dependencies: [
                .product(name: "KeyboardShortcuts", package: "KeyboardShortcuts"),
                .product(name: "Kokoro", package: "Kokoro"),
                .product(name: "Sparkle", package: "Sparkle")
            ],
            path: "Sources/Glider",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
