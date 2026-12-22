// swift-tools-version:6.4
// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import PackageDescription

let package = Package(
    name: "AxolotyExamples",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "QuickStart", targets: ["QuickStart"]),
        .executable(name: "HostRuntimeExample", targets: ["HostRuntimeExample"]),
        .executable(name: "WireExample", targets: ["WireExample"]),
    ],
    dependencies: [
        .package(name: "Axoloty", path: ".."),
    ],
    targets: [
        .executableTarget(
            name: "QuickStart",
            dependencies: [
                .product(name: "Axoloty", package: "Axoloty"),
                .product(name: "AxolotyMQTT", package: "Axoloty"),
                .product(name: "AxolotyWire", package: "Axoloty"),
            ]
        ),
        .executableTarget(
            name: "HostRuntimeExample",
            dependencies: [
                .product(name: "Axoloty", package: "Axoloty"),
                .product(name: "AxolotyMQTT", package: "Axoloty"),
                .product(name: "AxolotyWire", package: "Axoloty"),
            ]
        ),
        .executableTarget(
            name: "WireExample",
            dependencies: [.product(name: "AxolotyWire", package: "Axoloty")]
        ),
        .testTarget(
            name: "HostRuntimeExampleTests",
            dependencies: [
                "HostRuntimeExample",
                .product(name: "Axoloty", package: "Axoloty"),
                .product(name: "AxolotyTestBroker", package: "Axoloty"),
                .product(name: "AxolotyWire", package: "Axoloty"),
            ]
        ),
    ]
)
