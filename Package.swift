// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GoPro360Kit",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "ReframeCore", targets: ["ReframeCore"]),
        .executable(name: "stitcher", targets: ["stitcher"]),
        .executable(name: "validate", targets: ["validate"]),
        .executable(name: "StitcherDroplet", targets: ["StitcherDroplet"]),
        .executable(name: "TrackerApp", targets: ["TrackerApp"]),
    ],
    targets: [
        .target(
            name: "CGPMF",
            path: "Sources/CGPMF",
            exclude: ["LICENSE-MIT", "LICENSE-APACHE", "LICENSE.txt", "GPMF_utils.c"],
            publicHeadersPath: "include"
        ),
        .target(
            name: "ReframeCore",
            dependencies: ["CGPMF"],
            path: "Sources/ReframeCore",
            exclude: ["Documentation.docc"],
            resources: [
                .copy("Shaders")
            ],
            linkerSettings: [
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("AppKit"),
                .linkedFramework("Vision"),
            ]
        ),
        .executableTarget(
            name: "stitcher",
            dependencies: ["ReframeCore"],
            path: "Sources/stitcher"
        ),
        .executableTarget(
            name: "validate",
            dependencies: ["ReframeCore"],
            path: "Sources/validate"
        ),
        .executableTarget(
            name: "StitcherDroplet",
            dependencies: ["ReframeCore"],
            path: "Apps/StitcherDroplet"
        ),
        .executableTarget(
            name: "TrackerApp",
            dependencies: ["ReframeCore"],
            path: "Apps/TrackerApp"
        ),
        // XCTest target kept for when full Xcode is available; use `swift run validate` otherwise.
        .testTarget(
            name: "ReframeCoreTests",
            dependencies: ["ReframeCore"],
            path: "Tests/ReframeCoreTests"
        ),
    ]
)
