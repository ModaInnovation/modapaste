// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "modaPaste",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    dependencies: [
        // PR 灰度验证阶段锁定 ModaKit PR #1 提交 SHA；待 ModaKit#1 合入并打 v0.1.0 tag 后切为 exact: "0.1.0"。
        .package(
            url: "https://github.com/ModaInnovation/ModaKit.git",
            revision: "92bc6766035a27bd22f5603e250e405e510cc7d3"
        ),
    ],
    targets: [
        .executableTarget(
            name: "modaPaste",
            dependencies: [
                .product(name: "ModaDesign", package: "ModaKit"),
                .product(name: "ModaAppCore", package: "ModaKit"),
                .product(name: "ModaUpdate", package: "ModaKit"),
            ],
            path: "Sources/modaPaste"
        ),
        .testTarget(
            name: "modaPasteTests",
            dependencies: [
                "modaPaste",
                .product(name: "ModaDesign", package: "ModaKit"),
                .product(name: "ModaAppCore", package: "ModaKit"),
            ]
        ),
    ],
    swiftLanguageModes: [.v5]
)
