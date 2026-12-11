// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "IconiqKit",
    platforms: [.iOS(.v17)],
    products: [
        .library(name: "IconiqCore", targets: ["IconiqCore"]),
        .library(name: "IconiqSpeech", targets: ["IconiqSpeech"]),
        .library(name: "IconiqCleanup", targets: ["IconiqCleanup"]),
        .library(name: "IconiqCloud", targets: ["IconiqCloud"]),
        .library(name: "IconiqSync", targets: ["IconiqSync"]),
        .library(name: "IconiqMedia", targets: ["IconiqMedia"]),
        .library(name: "IconiqUI", targets: ["IconiqUI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/FluidInference/FluidAudio", exact: "0.18.6", traits: ["Diarizer"]),
    ],
    targets: [
        .target(
            name: "IconiqCore",
            dependencies: [],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "IconiqSpeech",
            dependencies: [
                .target(name: "IconiqCore"),
                .product(name: "FluidAudio", package: "FluidAudio"),
            ],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "IconiqCleanup",
            dependencies: [.target(name: "IconiqCore")],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [.linkedLibrary("z")]
        ),
        .target(
            name: "IconiqCloud",
            dependencies: [.target(name: "IconiqCore")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "IconiqSync",
            dependencies: [.target(name: "IconiqCore")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "IconiqMedia",
            dependencies: [.target(name: "IconiqCore")],
            resources: [.copy("KaTeX")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(
            name: "IconiqUI",
            dependencies: [.target(name: "IconiqCore")],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "IconiqCoreTests",
            dependencies: ["IconiqCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "IconiqSpeechTests",
            dependencies: ["IconiqSpeech"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "IconiqCleanupTests",
            dependencies: ["IconiqCleanup", "IconiqCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "IconiqCloudTests",
            dependencies: ["IconiqCloud"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "IconiqSyncTests",
            dependencies: ["IconiqSync", "IconiqCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "IconiqMediaTests",
            dependencies: ["IconiqMedia"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "IconiqUITests",
            dependencies: ["IconiqUI", "IconiqCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
