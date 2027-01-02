// swift-tools-version:6.4
// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

import PackageDescription

let package = Package(
    name: "ZenohFaultProbeExample",
    platforms: [.macOS("26.0")],
    products: [
        .executable(name: "ZenohFaultProbe", targets: ["ZenohFaultProbe"]),
    ],
    dependencies: [
        .package(name: "Axoloty", path: "../..", traits: ["Zenoh"]),
    ],
    targets: [
        .target(
            name: "FaultProbeCore",
            dependencies: [.product(name: "AxolotyWire", package: "Axoloty")]
        ),
        .executableTarget(
            name: "ZenohFaultProbe",
            dependencies: [
                "FaultProbeCore",
                .product(name: "Axoloty", package: "Axoloty"),
                .product(name: "AxolotyWire", package: "Axoloty"),
                .product(name: "AxolotyZenoh", package: "Axoloty"),
            ]
        ),
        .testTarget(name: "FaultProbeCoreTests", dependencies: ["FaultProbeCore"]),
    ]
)
