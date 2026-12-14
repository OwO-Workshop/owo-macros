// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "owo-macros-v2",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(
            name: "OwoCtlSwift",
            targets: ["OwoCtlSwift"]
        ),
        .library(
            name: "OwoMacros",
            targets: ["OwoMacros"]
        ),
        .library(
            name: "OwoMacrosUI",
            targets: ["OwoMacrosUI"]
        ),
        .executable(
            name: "owo-macrosd",
            targets: ["owo-macrosd"]
        ),
    ],
    dependencies: [],
    targets: [
        .target(
            name: "OwoCtlSwift",
            dependencies: [],
            path: "Sources/OwoCtlSwift"
        ),
        .target(
            name: "OwoMacros",
            dependencies: ["OwoCtlSwift"],
            path: "Sources/OwoMacros/Core"
        ),
        .target(
            name: "OwoMacrosUI",
            dependencies: ["OwoMacros", "OwoCtlSwift"],
            path: "Sources/OwoMacros/UI"
        ),
        .executableTarget(
            name: "owo-macrosd",
            dependencies: ["OwoCtlSwift", "OwoMacros", "OwoMacrosUI"],
            path: "Sources/OwoMacros/Daemon"
        ),
        .testTarget(
            name: "OwoCtlSwiftTests",
            dependencies: ["OwoCtlSwift"],
            path: "Tests/OwoCtlSwiftTests",
            resources: [.copy("Fixtures")]
        ),
        .testTarget(
            name: "OwoMacrosTests",
            dependencies: ["OwoMacros", "OwoMacrosUI", "OwoCtlSwift"],
            path: "Tests/OwoMacrosTests"
        ),
    ]
)
