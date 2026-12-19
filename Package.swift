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
            revision: "c9457466ae4c6c8a0ef9248c1bdd55d4daf91052"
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
