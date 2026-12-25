// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Testing

import AxolotyZenoh
import AxolotyZenohCore

@Suite("Zenoh binding configuration")
struct ZenohBindingConfigurationTests {
    @Test("accepts the client configuration fields and supported boundaries")
    func acceptsConfigurationAndBoundaries() throws(ZenohBindingConfigurationError) {
        let configuration = try ZenohBindingConfiguration(
            mode: .client,
            connectEndpoint: String(repeating: "x", count: 512),
            maximumProfileKeyBytes: 256,
            maximumExternalRoutes: ZenohBindingConfiguration.maximumExternalRouteCapacity,
            receiveKeyCapacity: 256,
            receivePayloadCapacity: 2048
        )

        #expect(configuration.mode == .client)
        #expect(configuration.connectEndpoint.utf8.count == 512)
        #expect(configuration.maximumProfileKeyBytes == 256)
        #expect(configuration.maximumExternalRoutes == ZenohBindingConfiguration.maximumExternalRouteCapacity)
        #expect(configuration.receiveKeyCapacity == 256)
        #expect(configuration.receivePayloadCapacity == 2048)

        let minimums = try ZenohBindingConfiguration(
            connectEndpoint: "x",
            maximumProfileKeyBytes: 1,
            maximumExternalRoutes: 1,
            receiveKeyCapacity: 1,
            receivePayloadCapacity: 1
        )
        #expect(minimums.connectEndpoint == "x")
        #expect(minimums.maximumProfileKeyBytes == 1)
        #expect(minimums.maximumExternalRoutes == 1)
        #expect(minimums.receiveKeyCapacity == 1)
        #expect(minimums.receivePayloadCapacity == 1)
    }

    @Test("defaults only to client router settings and bounded receive capacities")
    func defaultsStayWithinMVP() throws(ZenohBindingConfigurationError) {
        let configuration = try ZenohBindingConfiguration()

        #expect(configuration.mode == .client)
        #expect(configuration.connectEndpoint == "tcp/127.0.0.1:7447")
        #expect(configuration.maximumProfileKeyBytes == 256)
        #expect(configuration.maximumExternalRoutes == ZenohBindingConfiguration.maximumExternalRouteCapacity)
        #expect(configuration.receiveKeyCapacity == ZenohFrameStorage.keyCapacity)
        #expect(configuration.receivePayloadCapacity == ZenohFrameStorage.payloadCapacity)
        #expect(configuration.maximumPayloadBytes == ZenohBindingConfiguration.defaultPayloadCapacity)
    }

    @Test("accepts hosted payload limits up to 8 MiB publicly and rejects values above it")
    func hostedPayloadBounds() throws(ZenohBindingConfigurationError) {
        let hosted = try ZenohBindingConfiguration(maximumPayloadBytes: ZenohBindingConfiguration.maximumHostedPayloadBytes)
        #expect(hosted.maximumPayloadBytes == 8 * 1024 * 1024)
        #expect(hosted.receivePayloadCapacity == 8 * 1024 * 1024)

        let narrowedReceive = try ZenohBindingConfiguration(
            receivePayloadCapacity: 4_096,
            maximumPayloadBytes: 8 * 1024 * 1024
        )
        #expect(narrowedReceive.maximumPayloadBytes == 8 * 1024 * 1024)
        #expect(narrowedReceive.receivePayloadCapacity == 4_096)

        for invalid in [0, 8 * 1024 * 1024 + 1, 64 * 1024 * 1024] {
            #expect(throws: ZenohBindingConfigurationError.maximumPayloadBytesOutOfRange) {
                try ZenohBindingConfiguration(maximumPayloadBytes: invalid)
            }
        }
        #expect(throws: ZenohBindingConfigurationError.receivePayloadCapacityOutOfRange) {
            try ZenohBindingConfiguration(receivePayloadCapacity: 4_097, maximumPayloadBytes: 4_096)
        }
    }

    @Test("rejects invalid endpoint bytes and endpoint length")
    func rejectsInvalidEndpoints() {
        #expect(throws: ZenohBindingConfigurationError.invalidConnectEndpoint) {
            try ZenohBindingConfiguration(connectEndpoint: "")
        }
        #expect(throws: ZenohBindingConfigurationError.invalidConnectEndpoint) {
            try ZenohBindingConfiguration(connectEndpoint: String(repeating: "x", count: 513))
        }
        #expect(throws: ZenohBindingConfigurationError.invalidConnectEndpoint) {
            try ZenohBindingConfiguration(connectEndpoint: "tcp/router\n")
        }
        #expect(throws: ZenohBindingConfigurationError.invalidConnectEndpoint) {
            try ZenohBindingConfiguration(connectEndpoint: "tcp/127.0.0.1 :7447")
        }
        #expect(throws: ZenohBindingConfigurationError.invalidConnectEndpoint) {
            try ZenohBindingConfiguration(connectEndpoint: "tcp/\"router\"")
        }
        #expect(throws: ZenohBindingConfigurationError.invalidConnectEndpoint) {
            try ZenohBindingConfiguration(connectEndpoint: "tcp/router\\path")
        }
    }

    @Test("reports each invalid capacity with its typed error")
    func reportsSpecificCapacityErrors() {
        #expect(throws: ZenohBindingConfigurationError.maximumProfileKeyBytesOutOfRange) {
            try ZenohBindingConfiguration(maximumProfileKeyBytes: 0)
        }
        #expect(throws: ZenohBindingConfigurationError.maximumProfileKeyBytesOutOfRange) {
            try ZenohBindingConfiguration(maximumProfileKeyBytes: 257)
        }
        #expect(throws: ZenohBindingConfigurationError.maximumExternalRoutesOutOfRange) {
            try ZenohBindingConfiguration(maximumExternalRoutes: 0)
        }
        #expect(throws: ZenohBindingConfigurationError.maximumExternalRoutesOutOfRange) {
            try ZenohBindingConfiguration(
                maximumExternalRoutes: ZenohBindingConfiguration.maximumExternalRouteCapacity + 1
            )
        }
        #expect(throws: ZenohBindingConfigurationError.receiveKeyCapacityOutOfRange) {
            try ZenohBindingConfiguration(receiveKeyCapacity: 0)
        }
        #expect(throws: ZenohBindingConfigurationError.receiveKeyCapacityOutOfRange) {
            try ZenohBindingConfiguration(receiveKeyCapacity: 257)
        }
        #expect(throws: ZenohBindingConfigurationError.receivePayloadCapacityOutOfRange) {
            try ZenohBindingConfiguration(receivePayloadCapacity: 0)
        }
        #expect(throws: ZenohBindingConfigurationError.receivePayloadCapacityOutOfRange) {
            try ZenohBindingConfiguration(receivePayloadCapacity: 2049)
        }
    }

    @Test("the public configuration exposes only the MVP fields")
    func configurationHasNoGeneralEscapeHatch() throws(ZenohBindingConfigurationError) {
        let configuration = try ZenohBindingConfiguration()
        let mirror = Mirror(reflecting: configuration)
        let labels = Set(mirror.children.compactMap(\.label))

        #expect(labels == [
            "mode",
            "connectEndpoint",
            "multicastScoutingEnabled",
            "gossipScoutingEnabled",
            "maximumProfileKeyBytes",
            "maximumExternalRoutes",
            "receiveKeyCapacity",
            "receivePayloadCapacity",
            "maximumPayloadBytes",
        ])
    }

    @Test("peer mode defaults to scouting discovery and an empty endpoint")
    func peerDefaultsToScouting() throws(ZenohBindingConfigurationError) {
        let configuration = try ZenohBindingConfiguration(mode: .peer)

        #expect(configuration.mode == .peer)
        #expect(configuration.connectEndpoint == "")
        #expect(configuration.multicastScoutingEnabled)
    }

    @Test("client mode defaults to a router endpoint with scouting disabled")
    func clientDefaultsToRouter() throws(ZenohBindingConfigurationError) {
        let configuration = try ZenohBindingConfiguration()

        #expect(configuration.mode == .client)
        #expect(configuration.connectEndpoint == "tcp/127.0.0.1:7447")
        #expect(!configuration.multicastScoutingEnabled)
    }

    @Test("peer mode accepts an explicit endpoint and scouting choice")
    func peerAcceptsExplicitSettings() throws(ZenohBindingConfigurationError) {
        let configuration = try ZenohBindingConfiguration(
            mode: .peer,
            connectEndpoint: "tcp/127.0.0.1:7447",
            multicastScoutingEnabled: false
        )

        #expect(configuration.mode == .peer)
        #expect(configuration.connectEndpoint == "tcp/127.0.0.1:7447")
        #expect(!configuration.multicastScoutingEnabled)
    }

    @Test("peer mode still rejects malformed endpoint bytes")
    func peerRejectsInvalidEndpointBytes() {
        #expect(throws: ZenohBindingConfigurationError.invalidConnectEndpoint) {
            try ZenohBindingConfiguration(mode: .peer, connectEndpoint: "tcp/router\n")
        }
        #expect(throws: ZenohBindingConfigurationError.invalidConnectEndpoint) {
            try ZenohBindingConfiguration(mode: .peer, connectEndpoint: String(repeating: "x", count: 513))
        }
    }
}
#endif
