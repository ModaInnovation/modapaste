// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "modaPaste",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(
            name: "modaPaste",
            path: "Sources/modaPaste"
        ),
        .testTarget(
            name: "modaPasteTests",
            dependencies: ["modaPaste"]
        ),
    ],
    swiftLanguageModes: [.v5]
)
