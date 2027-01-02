// swift-tools-version:6.4
// The swift-tools-version declares the minimum version of Swift required to build this package.

import CompilerPluginSupport
import PackageDescription

let package = Package(
    name: "Axoloty",
    defaultLocalization: "en",
    platforms: [
        .macOS("26.0"),
        .iOS("26.0"),
    ],
    products: [
        .library(
            name: "Axoloty",
            targets: ["Axoloty"]
        ),
        .library(
            name: "AxolotyWire",
            targets: ["AxolotyWire"]
        ),
        .library(
            name: "AxolotyProtocol",
            targets: ["AxolotyProtocol"]
        ),
        .library(
            name: "AxolotyObjectModel",
            targets: ["AxolotyObjectModel"]
        ),
        .library(
            name: "AxolotyCoatyModels",
            targets: ["AxolotyCoatyModels"]
        ),
        .library(
            name: "AxolotyMQTT",
            targets: ["AxolotyMQTT"]
        ),
        .library(
            name: "AxolotyZenoh",
            targets: ["AxolotyZenoh"]
        ),
        .library(
            name: "AxolotyIoRouting",
            targets: ["AxolotyIoRouting"]
        ),
        .library(
            name: "AxolotySensorThingsModel",
            targets: ["AxolotySensorThingsModel"]
        ),
        .library(
            name: "AxolotySensorThings",
            targets: ["AxolotySensorThings"]
        ),
        .library(
            name: "AxolotyStaticRuntime",
            targets: ["AxolotyStaticRuntime"]
        ),
        // An in-process MQTT broker for application tests.
        .library(
            name: "AxolotyTestBroker",
            targets: ["AxolotyTestBroker"]
        ),
    ],
    traits: [
        .trait(name: "Zenoh", description: "Enable the experimental host Zenoh transport and its native SDK dependency.")
    ],
    dependencies: [
        .package(url: "https://github.com/swift-server-community/mqtt-nio.git", from: "2.13.0"),
        // The SwiftNIO and SwiftNIO SSL minimums are the first releases that fix
        // GHSA-f9ww-2gg7-g965, GHSA-jxv2-8c92-h44j and GHSA-xfxg-9975-pc2j.
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.106.0"),
        .package(url: "https://github.com/apple/swift-nio-ssl.git", from: "2.37.2"),
        .package(url: "https://github.com/apple/swift-nio-transport-services.git", from: "1.28.0"),
        .package(url: "https://github.com/FlineDev/ErrorKit.git", from: "1.2.1"),
        // A fork, because the upstream manifest for Swift 6.2.3 and later does not
        // declare the IkigaJSONCore product (orlandos-nl/swift-json#63). Before
        // changing the pin, run `make check-embedded-core-consumer` and confirm
        // that AxolotyWire still links no SwiftNIO target.
        .package(url: "https://github.com/phynics/swift-json.git", exact: "2.5.3"),
        .package(url: "https://github.com/swiftlang/swift-docc-plugin.git", from: "1.5.0"),
        // Matches the Swift 6.4 toolchain. Version 603 breaks the macro tests.
        .package(url: "https://github.com/swiftlang/swift-syntax.git", "604.0.0"..<"605.0.0"),
    ],
    targets: [
        .systemLibrary(
            name: "CZenohC",
            path: "Packages/AxolotyZenoh/Sources/CZenohC",
            pkgConfig: "zenohc"
        ),
        .target(
            name: "CAxolotyZenoh",
            dependencies: [.target(name: "CZenohC", condition: .when(traits: ["Zenoh"]))],
            path: "Packages/AxolotyZenoh/Sources/CAxolotyZenoh",
            publicHeadersPath: "include",
            cSettings: [
                .define("AXOLOTY_ROOT_PACKAGE"),
                .define("AXOLOTY_ENABLE_ZENOH", .when(traits: ["Zenoh"])),
            ]
        ),
        .target(
            name: "AxolotyZenohCore",
            dependencies: [
                .target(name: "CAxolotyZenoh", condition: .when(traits: ["Zenoh"])),
                .target(name: "AxolotyWire", condition: .when(traits: ["Zenoh"])),
            ],
            path: "Packages/AxolotyZenoh/Sources/AxolotyZenohCore",
            swiftSettings: [.define("AXOLOTY_ROOT_PACKAGE")]
        ),
        .target(
            name: "AxolotyZenoh",
            dependencies: [
                .target(name: "AxolotyZenohCore", condition: .when(traits: ["Zenoh"])),
                .target(name: "Axoloty", condition: .when(traits: ["Zenoh"])),
                .target(name: "AxolotyProtocol", condition: .when(traits: ["Zenoh"])),
                .target(name: "AxolotyWire", condition: .when(traits: ["Zenoh"])),
            ],
            path: "Packages/AxolotyZenoh/Sources/AxolotyZenoh",
            swiftSettings: [.define("AXOLOTY_ROOT_PACKAGE")]
        ),
        .target(
            name: "AxolotyZenohContract",
            path: "Packages/AxolotyZenoh/Sources/AxolotyZenohContract",
            resources: [.copy("Resources/axoloty-zenoh-facade-v2.json")]
        ),
        .target(
            name: "CAxolotyZenohTestSupport",
            dependencies: [.target(name: "CZenohC", condition: .when(traits: ["Zenoh"]))],
            path: "Packages/AxolotyZenoh/Tests/CAxolotyZenohTestSupport",
            publicHeadersPath: "include",
            cSettings: [
                .define("AXOLOTY_ROOT_PACKAGE"),
                .define("AXOLOTY_ENABLE_ZENOH", .when(traits: ["Zenoh"])),
            ]
        ),
        .testTarget(
            name: "CAxolotyZenohTests",
            dependencies: [
                .target(name: "CAxolotyZenoh", condition: .when(traits: ["Zenoh"])),
                .target(name: "CAxolotyZenohTestSupport", condition: .when(traits: ["Zenoh"])),
                .target(name: "AxolotyZenohContract", condition: .when(traits: ["Zenoh"])),
            ],
            path: "Packages/AxolotyZenoh/ContractSuite",
            swiftSettings: [.define("AXOLOTY_ROOT_PACKAGE")]
        ),
        .testTarget(
            name: "AxolotyZenohCoreTests",
            dependencies: [
                .target(name: "AxolotyZenohCore", condition: .when(traits: ["Zenoh"])),
                .target(name: "CAxolotyZenoh", condition: .when(traits: ["Zenoh"])),
                .target(name: "CAxolotyZenohTestSupport", condition: .when(traits: ["Zenoh"])),
            ],
            path: "Packages/AxolotyZenoh/Tests/AxolotyZenohCoreTests",
            swiftSettings: [.define("AXOLOTY_ROOT_PACKAGE")]
        ),
        .testTarget(
            name: "AxolotyZenohTests",
            dependencies: [
                .target(name: "AxolotyZenoh", condition: .when(traits: ["Zenoh"])),
                .target(name: "AxolotyTransportContractTestSupport", condition: .when(traits: ["Zenoh"])),
                .target(name: "AxolotyProtocolTraceTestSupport", condition: .when(traits: ["Zenoh"])),
                .target(name: "AxolotyStackTestSupport", condition: .when(traits: ["Zenoh"])),
                .target(name: "AxolotyTestBroker", condition: .when(traits: ["Zenoh"])),
                .target(name: "AxolotyMQTT", condition: .when(traits: ["Zenoh"])),
                .target(name: "Axoloty", condition: .when(traits: ["Zenoh"])),
                .target(name: "AxolotyProtocol", condition: .when(traits: ["Zenoh"])),
                .target(name: "AxolotyStaticRuntime", condition: .when(traits: ["Zenoh"])),
                .target(name: "AxolotyObjectModel", condition: .when(traits: ["Zenoh"])),
                .target(name: "AxolotyWire", condition: .when(traits: ["Zenoh"])),
            ],
            path: "Packages/AxolotyZenoh/Tests/AxolotyZenohTests",
            swiftSettings: [.define("AXOLOTY_ROOT_PACKAGE")]
        ),
        .macro(
            name: "AxolotyStaticRuntimeMacrosImplementation",
            dependencies: [
                .product(name: "SwiftCompilerPlugin", package: "swift-syntax"),
                .product(name: "SwiftDiagnostics", package: "swift-syntax"),
                .product(name: "SwiftSyntax", package: "swift-syntax"),
                .product(name: "SwiftSyntaxBuilder", package: "swift-syntax"),
                .product(name: "SwiftSyntaxMacros", package: "swift-syntax"),
            ],
            path: "Packages/AxolotyStaticRuntime/Sources/AxolotyStaticRuntimeMacrosImplementation"
        ),
        .target(
            name: "AxolotyWire",
            dependencies: [
                .product(name: "IkigaJSONCore", package: "swift-json"),
            ],
            path: "Packages/AxolotyWire/Sources/AxolotyWire",
            // The embedded-core-consumer gate remains the enforcing portability check.
            swiftSettings: [.treatWarning("EmbeddedRestrictions", as: .warning)]
        ),
        .target(
            name: "AxolotyProtocol",
            dependencies: ["AxolotyWire", "AxolotyObjectModel"],
            path: "Packages/AxolotyProtocol/Sources/AxolotyProtocol",
            // The embedded-core-consumer gate remains the enforcing portability check.
            swiftSettings: [.treatWarning("EmbeddedRestrictions", as: .warning)]
        ),
        .target(
            name: "AxolotyObjectModel",
            dependencies: ["AxolotyWire"],
            path: "Packages/AxolotyObjectModel/Sources/AxolotyObjectModel",
            // The embedded-core-consumer gate remains the enforcing portability check.
            swiftSettings: [.treatWarning("EmbeddedRestrictions", as: .warning)]
        ),
        .target(
            name: "AxolotyCoatyModels",
            dependencies: ["AxolotyObjectModel"],
            path: "Packages/AxolotyCoatyModels/Sources/AxolotyCoatyModels",
            // The embedded-core-consumer gate remains the enforcing portability check.
            swiftSettings: [.treatWarning("EmbeddedRestrictions", as: .warning)]
        ),
        .target(
            name: "AxolotyIoRouting",
            dependencies: ["Axoloty", "AxolotyProtocol", "AxolotyObjectModel", "AxolotyWire"],
            path: "Packages/AxolotyIoRouting/Sources/AxolotyIoRouting"
        ),
        // SensorThings schemas and JSON shaping. Depends only on the portable
        // object model, so a consumer that encodes or decodes SensorThings
        // values needs no runtime.
        .target(
            name: "AxolotySensorThingsModel",
            dependencies: ["AxolotyObjectModel", "AxolotyWire"],
            path: "Packages/AxolotySensorThings/Sources/AxolotySensorThingsModel"
        ),
        .target(
            name: "AxolotySensorThings",
            dependencies: ["Axoloty", "AxolotySensorThingsModel", "AxolotyObjectModel", "AxolotyProtocol", "AxolotyWire"],
            path: "Packages/AxolotySensorThings/Sources/AxolotySensorThings"
        ),
        .target(
            name: "AxolotyStaticRuntime",
            dependencies: [
                "AxolotyProtocol",
                "AxolotyObjectModel",
                "AxolotyWire",
                "AxolotyStaticRuntimeMacrosImplementation",
            ],
            path: "Packages/AxolotyStaticRuntime/Sources/AxolotyStaticRuntime",
            // The embedded-core-consumer gate remains the enforcing portability check.
            swiftSettings: [.treatWarning("EmbeddedRestrictions", as: .warning)]
        ),
        .target(
            name: "Axoloty",
            dependencies: [
                "AxolotyWire",
                "AxolotyProtocol",
                "AxolotyObjectModel",
                .product(name: "ErrorKit", package: "ErrorKit"),
            ],
            path: "Source",
            sources: [
                "Common/AxolotyError.swift",
                "Common/UUID16+Foundation.swift",
                "Runtime/AxolotyRuntimeConfiguration.swift",
                "Runtime/AxolotyRuntimeEvents.swift",
                "Runtime/AxolotyRuntimeOperations.swift",
                "Runtime/AxolotyRuntimeDiagnostics.swift",
                "Runtime/AxolotyRuntimeObservations.swift",
                "Runtime/AxolotyRuntimeTransport.swift",
                "Runtime/AxolotyRuntimeTransportCounters.swift",
                "Runtime/AxolotyRuntimeHandlers.swift",
                "Runtime/AxolotyRuntimeDefinition.swift",
                "Runtime/AxolotyRuntimeDefinition+IO.swift",
                "Runtime/AxolotyRuntime.swift",
                "Runtime/AxolotyRuntimeFacade.swift",
                "Runtime/AxolotyRuntimeScopes.swift",
                "Runtime/AxolotyRuntimeErrorMessages.swift",
                "Runtime/AxolotyRuntimeReconnect.swift",
                "Runtime/AxolotyRuntimeScopeCalls.swift",
                "Runtime/AxolotyRuntimeValueCodec.swift",
                "Runtime/AxolotyRuntimeContractWire.swift",
                "Runtime/AxolotyRuntimeContracts.swift",
                "Runtime/AxolotyRuntimeContractRemoteErrors.swift",
                "Runtime/AxolotyRuntimeContractRequests.swift",
                "Runtime/AxolotyRuntimeContractResponders.swift",
                "Runtime/AxolotyRuntimeRequestMatching.swift",
                "Runtime/AxolotyRuntimeTypedObservation.swift",
                "Runtime/IO/ExternalIoRoute.swift",
                "Runtime/IO/RuntimeIO.swift",
                "Runtime/IO/RuntimeTypedIoState.swift",
                "Runtime/RuntimeLifecyclePayload.swift",
                "Runtime/RuntimeWirePayload.swift",
                "Runtime/Executor/ProtocolExecutor+Outbound.swift",
                "Runtime/Executor/ProtocolExecutor+Conformance.swift",
                "Runtime/Executor/ProtocolExecutor+Handlers.swift",
                "Runtime/Executor/ProtocolExecutor+Links.swift",
                "Runtime/Executor/ProtocolExecutor+Liveliness.swift",
                "Runtime/Executor/ProtocolExecutor+Presence.swift",
                "Runtime/Executor/ProtocolExecutor+Replace.swift",
                "Runtime/Executor/ProtocolExecutor+PublicationLimits.swift",
                "Runtime/Executor/ProtocolExecutor+Ingress.swift",
                "Runtime/Executor/ProtocolExecutor+Events.swift",
                "Runtime/Executor/ProtocolExecutor+OrderedEvents.swift",
                "Runtime/Executor/ProtocolExecutor+OrderedReader.swift",
                "Runtime/Executor/ProtocolExecutor+OrderedRounds.swift",
                "Runtime/Executor/ProtocolExecutor+Requests.swift",
                "Runtime/Executor/ProtocolExecutor+OutboundPump.swift",
                "Runtime/Executor/ProtocolExecutor+WaitingPublish.swift",
                "Runtime/Executor/ProtocolExecutor+Diagnostics.swift",
                "Runtime/Executor/ProtocolExecutor+Scopes.swift",
                "Runtime/RuntimeModules.swift",
                "Runtime/RuntimeSupport.swift",
                "Runtime/RuntimeEventSink.swift",
                "Runtime/RuntimeRetention.swift",
                "Runtime/RuntimePeerLeases.swift",
                "Runtime/RuntimeEnvelopeCodec.swift",
                "Runtime/RuntimePresenceClock.swift",
                "Runtime/RuntimeOrderedReader.swift",
                "Runtime/CoatyRoute.swift",
            ]
        ),
        // The MQTT transport adapter. Every MQTT and NIO dependency lives
        // here, so a consumer of the runtime alone links none of them.
        .target(
            name: "AxolotyMQTT",
            dependencies: [
                "Axoloty",
                "AxolotyProtocol",
                "AxolotyWire",
                .product(name: "MQTTNIO", package: "mqtt-nio"),
                .product(name: "NIO", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
                .product(
                    name: "NIOSSL",
                    package: "swift-nio-ssl",
                    condition: .when(platforms: [.linux])
                ),
                .product(
                    name: "NIOTransportServices",
                    package: "swift-nio-transport-services",
                    condition: .when(platforms: [.macOS, .iOS])
                ),
            ],
            path: "Packages/AxolotyMQTT/Sources/AxolotyMQTT"
        ),
        .testTarget(
            name: "AxolotyMQTTTests",
            dependencies: [
                "AxolotyMQTT",
                "Axoloty",
                "AxolotyProtocol",
                "AxolotyWire",
                "AxolotyTransportContractTestSupport",
            ],
            path: "Packages/AxolotyMQTT/Tests/AxolotyMQTTTests"
        ),
        .target(
            name: "AxolotyTestSupport",
            path: "Tests/AxolotyTestSupport"
        ),
        .target(
            name: "AxolotyTransportContractTestSupport",
            dependencies: ["Axoloty", "AxolotyProtocol"],
            path: "Packages/AxolotyTransportContractTestSupport/Sources/AxolotyTransportContractTestSupport"
        ),
        .target(
            name: "AxolotyProtocolTraceTestSupport",
            dependencies: [
                "Axoloty", "AxolotyObjectModel", "AxolotyProtocol", "AxolotyStaticRuntime", "AxolotyWire",
            ],
            path: "Packages/AxolotyProtocolTraceTestSupport/Sources/AxolotyProtocolTraceTestSupport",
            resources: [
                .copy("trace.schema.json"),
                .copy("Fixtures/family-seeds.json"),
            ]
        ),
        // In-process MQTT 3.1.1 broker for hardware-free, container-free
        // end-to-end tests. It depends on NIO only, so it adds no new
        // dependency to the package. It is deliberately outside every shipped
        // product's dependency closure.
        .target(
            name: "AxolotyTestBroker",
            dependencies: [
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
            ],
            path: "Packages/AxolotyTestBroker/Sources/AxolotyTestBroker"
        ),
        .testTarget(
            name: "AxolotyTestBrokerTests",
            dependencies: [
                "AxolotyTestBroker",
                .product(name: "MQTTNIO", package: "mqtt-nio"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOPosix", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
            ],
            path: "Tests/AxolotyTestBrokerTests"
        ),
        .testTarget(
            name: "AxolotyTests",
            dependencies: [
                "AxolotyStackTestSupport",
                "Axoloty",
                "AxolotyWire",
                "AxolotyProtocol",
                "AxolotyStaticRuntime",
                "AxolotyTestSupport",
                "AxolotyTransportContractTestSupport",
                "AxolotyProtocolTraceTestSupport",
                .product(name: "ErrorKit", package: "ErrorKit"),
            ],
            path: "Tests/AxolotyTests",
            resources: [
                .process("WireCompatibility/Fixtures"),
                .process("WireCompatibility/Golden"),
            ]
        ),
        .testTarget(
            name: "AxolotyLiveWireTests",
            dependencies: [
                "AxolotyStackTestSupport",
                "AxolotyMQTT",
                "Axoloty",
                "AxolotyWire",
                "AxolotyProtocol",
                "AxolotyStaticRuntime",
                "AxolotyObjectModel",
                "AxolotyTestSupport",
                "AxolotyTestBroker",
            ],
            path: "Tests/AxolotyLiveWireTests"
        ),
        .testTarget(
            name: "AxolotyWireTests",
            dependencies: ["AxolotyWire"],
            path: "Packages/AxolotyWire/Tests/AxolotyWireTests"
        ),
        .testTarget(
            name: "AxolotyProtocolTests",
            dependencies: ["AxolotyProtocol", "AxolotyWire"],
            path: "Packages/AxolotyProtocol/Tests/AxolotyProtocolTests"
        ),
        .testTarget(
            name: "AxolotyObjectModelTests",
            dependencies: ["AxolotyObjectModel", "AxolotyWire"],
            path: "Packages/AxolotyObjectModel/Tests/AxolotyObjectModelTests"
        ),
        .testTarget(
            name: "AxolotyCoatyModelsTests",
            dependencies: ["AxolotyCoatyModels", "AxolotyObjectModel", "AxolotyWire"],
            path: "Packages/AxolotyCoatyModels/Tests/AxolotyCoatyModelsTests"
        ),
        .testTarget(
            name: "AxolotyIoRoutingTests",
            dependencies: ["AxolotyIoRouting", "Axoloty", "AxolotyProtocol", "AxolotyObjectModel", "AxolotyTestSupport", "AxolotyWire"],
            path: "Packages/AxolotyIoRouting/Tests/AxolotyIoRoutingTests"
        ),
        .testTarget(
            name: "AxolotySensorThingsTests",
            dependencies: ["AxolotySensorThingsModel", "AxolotySensorThings", "Axoloty", "AxolotyObjectModel", "AxolotyProtocol", "AxolotyTestSupport", "AxolotyWire"],
            path: "Packages/AxolotySensorThings/Tests/AxolotySensorThingsTests"
        ),
        .target(
            name: "AxolotyStackTestSupport",
            path: "Packages/AxolotyStaticRuntime/Tests/AxolotyStackTestSupport"
        ),
        .testTarget(
            name: "AxolotyStaticRuntimeTests",
            dependencies: [
                "AxolotyStackTestSupport",
                "AxolotyStaticRuntime",
                "AxolotyProtocol",
                "AxolotyObjectModel",
                "AxolotyWire",
                "AxolotyStaticRuntimeMacrosImplementation",
                .product(name: "SwiftSyntaxMacrosTestSupport", package: "swift-syntax"),
            ],
            path: "Packages/AxolotyStaticRuntime/Tests/AxolotyStaticRuntimeTests"
        ),
        // The tooling control plane. It intentionally has no product-runtime
        // dependencies so it can bootstrap repository workflows independently.
        // MQTT object inspector. The core target has no product-runtime
        // dependencies; the runtime target adds Axoloty-backed session and
        // application logic; the CLI target adds the entry point.
        // Axoloty MCP server. Depends on the inspector runtime for broker
        // connectivity and the official MCP Swift SDK for protocol.
        // Build-only release consumers for binary-size and dependency-closure
        // benchmarking (issue #299). Not shipped as products — they exist so
        // the linked binary size can be measured and to verify the
        // AxolotyWire consumer pulls no host runtime dependencies.
        .executableTarget(
            name: "AxolotyWireConsumer",
            dependencies: [
                "AxolotyWire",
            ],
            path: "Benchmarks/Consumers/AxolotyWireConsumer"
        ),
        .executableTarget(
            name: "AxolotyConsumer",
            dependencies: ["Axoloty"],
            path: "Benchmarks/Consumers/AxolotyConsumer"
        ),
        // Additional release consumers for binary-size attribution (issue
        // #353). Each anchors a different subsystem so its incremental
        // contribution to binary size can be measured.
        .executableTarget(
            name: "CommunicationConsumer",
            dependencies: ["Axoloty"],
            path: "Benchmarks/Consumers/CommunicationConsumer"
        ),
        .executableTarget(
            name: "IoRoutingConsumer",
            dependencies: ["AxolotyIoRouting"],
            path: "Benchmarks/Consumers/IoRoutingConsumer"
        ),
        .executableTarget(
            name: "SensorThingsConsumer",
            dependencies: ["AxolotySensorThingsModel", "AxolotySensorThings"],
            path: "Benchmarks/Consumers/SensorThingsConsumer"
        ),
        // Release-only wire benchmark executable (issue #300). Measures
        // p50/p95 latency for topic parse, DTO decode/encode, borrowed-message
        // validation, and combined parse-decode on every corpus case.
        .executableTarget(
            name: "WireBenchmark",
            dependencies: [
                "AxolotyWire",
                "AxolotyProtocol",
            ],
            path: "Benchmarks/WireBenchmark"
        ),
        // Dedicated host allocation-regression probe for the borrowed decode +
        // static routing hot path (issue #490). Wrapped in an instrumentation
        // (heaptrack) by check-benchmark-wire-allocation.sh to assert the
        // documented exact-zero steady-state allocation contract.
        .executableTarget(
            name: "WireAllocation",
            dependencies: [
                "AxolotyWire",
                "AxolotyProtocol",
            ],
            path: "Benchmarks/WireAllocation"
        ),
        // Warming regression probe for the static IO ownership primitives.
        // heaptrack compares short and long runs to require zero allocation
        // growth from macro dispatch and owning-action copy/visit operations.
        .executableTarget(
            name: "StaticIoOwnershipAllocation",
            dependencies: ["AxolotyStaticRuntime", "AxolotyProtocol", "AxolotyWire"],
            path: "Packages/AxolotyStaticRuntime/Benchmarks/StaticIoOwnershipAllocation"
        ),
    ],
    swiftLanguageModes: [.v6]
)
