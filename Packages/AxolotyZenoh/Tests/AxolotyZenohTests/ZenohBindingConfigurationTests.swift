// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Testing

import Axoloty
import AxolotyZenoh

@Suite("Zenoh binding configuration")
struct ZenohBindingConfigurationTests {
    @Test("accepts an endpoint of 1 to 512 bytes")
    func acceptsEndpointBoundaries() throws {
        for length in [1, 512] {
            let endpoint = String(repeating: "x", count: length)
            #expect(try ZenohBindingConfiguration(connectEndpoints: [endpoint]).connectEndpoints == [endpoint])
        }
    }

    @Test("the payload limit defaults to 2,048 bytes and goes up to 8 MiB")
    func hostedPayloadBounds() throws {
        #expect(try ZenohBindingConfiguration().maximumPayloadBytes == ZenohBindingConfiguration.defaultPayloadCapacity)
        #expect(ZenohBindingConfiguration.defaultPayloadCapacity == 2_048)
        #expect(ZenohBindingConfiguration.maximumHostedPayloadBytes == 8 * 1024 * 1024)
        for valid in [1, 8 * 1024 * 1024] {
            #expect(try ZenohBindingConfiguration(maximumPayloadBytes: valid).maximumPayloadBytes == valid)
        }
        for invalid in [0, 8 * 1024 * 1024 + 1, 64 * 1024 * 1024] {
            expectInvalid("maximumPayloadBytes", "1...8388608") {
                try ZenohBindingConfiguration(maximumPayloadBytes: invalid)
            }
        }
    }

    @Test("rejects invalid endpoint bytes and endpoint length")
    func rejectsInvalidEndpoints() {
        expectInvalid("connectEndpoints", "printable ASCII") {
            try ZenohBindingConfiguration(connectEndpoints: [""])
        }
        expectInvalid("connectEndpoints", "printable ASCII") {
            try ZenohBindingConfiguration(connectEndpoints: [String(repeating: "x", count: 513)])
        }
        expectInvalid("connectEndpoints", "printable ASCII") {
            try ZenohBindingConfiguration(connectEndpoints: ["tcp/router\n"])
        }
        expectInvalid("connectEndpoints", "printable ASCII") {
            try ZenohBindingConfiguration(connectEndpoints: ["tcp/127.0.0.1 :7447"])
        }
        expectInvalid("connectEndpoints", "printable ASCII") {
            try ZenohBindingConfiguration(connectEndpoints: ["tcp/\"router\""])
        }
        expectInvalid("connectEndpoints", "printable ASCII") {
            try ZenohBindingConfiguration(connectEndpoints: ["tcp/router\\path"])
        }
    }

    @Test("the public configuration has no other fields")
    func configurationHasNoGeneralEscapeHatch() throws {
        let configuration = try ZenohBindingConfiguration()
        let mirror = Mirror(reflecting: configuration)
        let labels = Set(mirror.children.compactMap(\.label))

        #expect(labels == [
            "mode",
            "connectEndpoints",
            "listenEndpoints",
            "multicastScoutingEnabled",
            "gossipScoutingEnabled",
            "maximumPayloadBytes",
        ])
    }

    @Test("peer mode defaults to scouting discovery and an empty endpoint")
    func peerDefaultsToScouting() throws {
        let configuration = try ZenohBindingConfiguration(mode: .peer)

        #expect(configuration.mode == .peer)
        #expect(configuration.connectEndpoints.isEmpty)
        #expect(configuration.multicastScoutingEnabled)
    }

    @Test("client mode defaults to a router endpoint with scouting disabled")
    func clientDefaultsToRouter() throws {
        let configuration = try ZenohBindingConfiguration()

        #expect(configuration.mode == .client)
        #expect(configuration.connectEndpoints == ["tcp/127.0.0.1:7447"])
        #expect(!configuration.multicastScoutingEnabled)
    }

    @Test("peer mode accepts an explicit endpoint and scouting choice")
    func peerAcceptsExplicitSettings() throws {
        let configuration = try ZenohBindingConfiguration(
            mode: .peer,
            connectEndpoints: ["tcp/127.0.0.1:7447"],
            multicastScoutingEnabled: false
        )

        #expect(configuration.mode == .peer)
        #expect(configuration.connectEndpoints == ["tcp/127.0.0.1:7447"])
        #expect(!configuration.multicastScoutingEnabled)
    }

    @Test("router mode needs a listen endpoint and scouts by default")
    func routerNeedsListenEndpoint() throws {
        let configuration = try ZenohBindingConfiguration(
            mode: .router, connectEndpoints: ["tcp/192.0.2.1:7447"], listenEndpoints: ["tcp/0.0.0.0:7447"]
        )

        #expect(configuration.connectEndpoints == ["tcp/192.0.2.1:7447"])
        #expect(configuration.listenEndpoints == ["tcp/0.0.0.0:7447"])
        #expect(configuration.multicastScoutingEnabled)
        expectInvalid("listenEndpoints", "router mode needs") {
            try ZenohBindingConfiguration(mode: .router)
        }
        expectInvalid("listenEndpoints", "printable ASCII") {
            try ZenohBindingConfiguration(mode: .peer, listenEndpoints: [""])
        }
    }

    @Test("client mode needs a connect endpoint and refuses listen endpoints")
    func clientEndpointRules() {
        expectInvalid("connectEndpoints", "client mode needs") {
            try ZenohBindingConfiguration(connectEndpoints: [])
        }
        expectInvalid("listenEndpoints", "client mode accepts no connections") {
            try ZenohBindingConfiguration(listenEndpoints: ["tcp/0.0.0.0:7448"])
        }
    }

    @Test("each endpoint list holds four entries")
    func endpointListsAreBounded() throws {
        let four = (1...4).map { "tcp/192.0.2.\($0):7447" }
        #expect(try ZenohBindingConfiguration(connectEndpoints: four).connectEndpoints == four)
        expectInvalid("connectEndpoints", "at most 4") {
            try ZenohBindingConfiguration(connectEndpoints: four + ["tcp/192.0.2.5:7447"])
        }
        expectInvalid("listenEndpoints", "at most 4") {
            try ZenohBindingConfiguration(mode: .peer, listenEndpoints: four + ["tcp/192.0.2.5:7447"])
        }
    }

    @Test("a host does not connect to its own listen endpoint", arguments: [
        ("tcp/192.0.2.1:7447", "tcp/192.0.2.1:7447", true),
        ("tcp/127.0.0.1:7447", "tcp/0.0.0.0:7447", true),
        ("tcp/localhost:7447", "tcp/[::]:7447#iface=eth0", true),
        ("tcp/[::1]:7447?prio=1", "tcp/[::]:7447", true),
        ("tcp/LOCALHOST:7447", "tcp/127.0.0.1:7447", true),
        ("tcp/127.0.0.1:7448", "tcp/0.0.0.0:7447", false),
        ("udp/127.0.0.1:7447", "tcp/0.0.0.0:7447", false),
        ("tcp/192.0.2.2:7447", "tcp/0.0.0.0:7447", false),
        ("tcp/127.0.0.1:0", "tcp/127.0.0.1:0", false),
    ])
    func refusesOwnListenEndpoint(connect: String, listen: String, isRefused: Bool) {
        let open = {
            try ZenohBindingConfiguration(mode: .router, connectEndpoints: [connect], listenEndpoints: [listen])
        }
        if isRefused {
            expectInvalid("connectEndpoints", "same configuration") { try open() }
        } else {
            #expect(throws: Never.self) { try open() }
        }
    }

    @Test("peer mode still rejects malformed endpoint bytes")
    func peerRejectsInvalidEndpointBytes() {
        expectInvalid("connectEndpoints", "printable ASCII") {
            try ZenohBindingConfiguration(mode: .peer, connectEndpoints: ["tcp/router\n"])
        }
        expectInvalid("connectEndpoints", "printable ASCII") {
            try ZenohBindingConfiguration(mode: .peer, connectEndpoints: [String(repeating: "x", count: 513)])
        }
    }

    /// Expects an error that names the setting and says what is wrong with it.
    private func expectInvalid(
        _ option: String, _ reason: String, sourceLocation: SourceLocation = #_sourceLocation,
        _ body: () throws -> ZenohBindingConfiguration
    ) {
        do {
            _ = try body()
            Issue.record("the configuration was accepted", sourceLocation: sourceLocation)
        } catch AxolotyError.invalidConfiguration(let actualOption, let actualReason) {
            #expect(actualOption == option, sourceLocation: sourceLocation)
            #expect(actualReason.contains(reason), sourceLocation: sourceLocation)
        } catch {
            Issue.record("unexpected error \(error)", sourceLocation: sourceLocation)
        }
    }
}
#endif
