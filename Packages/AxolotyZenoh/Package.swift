// swift-tools-version:6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.
// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import PackageDescription

// The standalone core package preserves the firmware source boundary.
let package = Package(
    name: "AxolotyZenoh",
    platforms: [.macOS("26.0")],
    products: [.library(name: "AxolotyZenohCore", targets: ["AxolotyZenohCore"])],
    dependencies: [
        .package(name: "AxolotyWire", path: "../AxolotyWire", traits: []),
    ],
    targets: [
        .systemLibrary(name: "CZenohC", pkgConfig: "zenohc"),
        .target(
            name: "CAxolotyZenoh",
            dependencies: ["CZenohC"],
            path: "Sources/CAxolotyZenoh",
            publicHeadersPath: "include"
        ),
        .target(
            name: "AxolotyZenohCore",
            dependencies: [
                "CAxolotyZenoh",
                .product(name: "AxolotyWire", package: "AxolotyWire"),
            ],
            path: "Sources/AxolotyZenohCore"
        ),
    ]
)
