// swift-tools-version:6.4
// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import PackageDescription

let package = Package(
    name: "WireTrialPeer",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "WireTrialPeer", targets: ["WireTrialPeer"]),
    ],
    dependencies: [
        .package(name: "Axoloty", path: "../..", traits: ["Zenoh"]),
    ],
    targets: [
        .executableTarget(
            name: "WireTrialPeer",
            dependencies: [
                .product(name: "Axoloty", package: "Axoloty"),
                .product(name: "AxolotyZenoh", package: "Axoloty"),
                .product(name: "AxolotyWire", package: "Axoloty"),
            ]
        ),
    ]
)
