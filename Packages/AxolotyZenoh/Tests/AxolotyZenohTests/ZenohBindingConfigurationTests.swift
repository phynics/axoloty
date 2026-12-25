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
            connectEndpoints: [String(repeating: "x", count: 512)],
            maximumProfileKeyBytes: 256,
            maximumExternalRoutes: ZenohBindingConfiguration.maximumExternalRouteCapacity,
            receiveKeyCapacity: 256,
            receivePayloadCapacity: 2048
        )

        #expect(configuration.mode == .client)
        #expect(configuration.connectEndpoints.first?.utf8.count == 512)
        #expect(configuration.maximumProfileKeyBytes == 256)
        #expect(configuration.maximumExternalRoutes == ZenohBindingConfiguration.maximumExternalRouteCapacity)
        #expect(configuration.receiveKeyCapacity == 256)
        #expect(configuration.receivePayloadCapacity == 2048)

        let minimums = try ZenohBindingConfiguration(
            connectEndpoints: ["x"],
            maximumProfileKeyBytes: 1,
            maximumExternalRoutes: 1,
            receiveKeyCapacity: 1,
            receivePayloadCapacity: 1
        )
        #expect(minimums.connectEndpoints == ["x"])
        #expect(minimums.maximumProfileKeyBytes == 1)
        #expect(minimums.maximumExternalRoutes == 1)
        #expect(minimums.receiveKeyCapacity == 1)
        #expect(minimums.receivePayloadCapacity == 1)
    }

    @Test("defaults only to client router settings and bounded receive capacities")
    func defaultsStayWithinMVP() throws(ZenohBindingConfigurationError) {
        let configuration = try ZenohBindingConfiguration()

        #expect(configuration.mode == .client)
        #expect(configuration.connectEndpoints == ["tcp/127.0.0.1:7447"])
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
            try ZenohBindingConfiguration(connectEndpoints: [""])
        }
        #expect(throws: ZenohBindingConfigurationError.invalidConnectEndpoint) {
            try ZenohBindingConfiguration(connectEndpoints: [String(repeating: "x", count: 513)])
        }
        #expect(throws: ZenohBindingConfigurationError.invalidConnectEndpoint) {
            try ZenohBindingConfiguration(connectEndpoints: ["tcp/router\n"])
        }
        #expect(throws: ZenohBindingConfigurationError.invalidConnectEndpoint) {
            try ZenohBindingConfiguration(connectEndpoints: ["tcp/127.0.0.1 :7447"])
        }
        #expect(throws: ZenohBindingConfigurationError.invalidConnectEndpoint) {
            try ZenohBindingConfiguration(connectEndpoints: ["tcp/\"router\""])
        }
        #expect(throws: ZenohBindingConfigurationError.invalidConnectEndpoint) {
            try ZenohBindingConfiguration(connectEndpoints: ["tcp/router\\path"])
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
            "connectEndpoints",
            "listenEndpoints",
            "multicastScoutingEnabled",
            "gossipScoutingEnabled",
            "security",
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
        #expect(configuration.connectEndpoints.isEmpty)
        #expect(configuration.multicastScoutingEnabled)
    }

    @Test("client mode defaults to a router endpoint with scouting disabled")
    func clientDefaultsToRouter() throws(ZenohBindingConfigurationError) {
        let configuration = try ZenohBindingConfiguration()

        #expect(configuration.mode == .client)
        #expect(configuration.connectEndpoints == ["tcp/127.0.0.1:7447"])
        #expect(!configuration.multicastScoutingEnabled)
    }

    @Test("peer mode accepts an explicit endpoint and scouting choice")
    func peerAcceptsExplicitSettings() throws(ZenohBindingConfigurationError) {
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
    func routerNeedsListenEndpoint() throws(ZenohBindingConfigurationError) {
        let configuration = try ZenohBindingConfiguration(
            mode: .router, connectEndpoints: ["tcp/192.0.2.1:7447"], listenEndpoints: ["tcp/0.0.0.0:7447"]
        )

        #expect(configuration.connectEndpoints == ["tcp/192.0.2.1:7447"])
        #expect(configuration.listenEndpoints == ["tcp/0.0.0.0:7447"])
        #expect(configuration.multicastScoutingEnabled)
        #expect(throws: ZenohBindingConfigurationError.invalidListenEndpoint) {
            try ZenohBindingConfiguration(mode: .router)
        }
        #expect(throws: ZenohBindingConfigurationError.invalidListenEndpoint) {
            try ZenohBindingConfiguration(mode: .peer, listenEndpoints: [""])
        }
    }

    @Test("client mode needs a connect endpoint and refuses listen endpoints")
    func clientEndpointRules() {
        #expect(throws: ZenohBindingConfigurationError.invalidConnectEndpoint) {
            try ZenohBindingConfiguration(connectEndpoints: [])
        }
        #expect(throws: ZenohBindingConfigurationError.listenEndpointsInClientMode) {
            try ZenohBindingConfiguration(listenEndpoints: ["tcp/0.0.0.0:7448"])
        }
    }

    @Test("each endpoint list holds four entries")
    func endpointListsAreBounded() throws(ZenohBindingConfigurationError) {
        let four = (1...4).map { "tcp/10.0.2.\($0):7447" }
        #expect(try ZenohBindingConfiguration(connectEndpoints: four).connectEndpoints == four)
        #expect(throws: ZenohBindingConfigurationError.tooManyEndpoints) {
            try ZenohBindingConfiguration(connectEndpoints: four + ["tcp/10.0.2.5:7447"])
        }
        #expect(throws: ZenohBindingConfigurationError.tooManyEndpoints) {
            try ZenohBindingConfiguration(mode: .peer, listenEndpoints: four + ["tcp/10.0.2.5:7447"])
        }
    }

    @Test("a host does not connect to its own listen endpoint", arguments: [
        ("tcp/10.0.2.1:7447", "tcp/10.0.2.1:7447", true),
        ("tcp/127.0.0.1:7447", "tcp/0.0.0.0:7447", true),
        ("tcp/localhost:7447", "tcp/[::]:7447#iface=eth0", true),
        ("tcp/[::1]:7447?prio=1", "tcp/[::]:7447", true),
        ("tcp/LOCALHOST:7447", "tcp/127.0.0.1:7447", true),
        ("tcp/127.0.0.1:7448", "tcp/0.0.0.0:7447", false),
        ("udp/127.0.0.1:7447", "tcp/0.0.0.0:7447", false),
        ("tcp/10.0.2.2:7447", "tcp/0.0.0.0:7447", false),
        ("tcp/127.0.0.1:0", "tcp/127.0.0.1:0", false),
    ])
    func refusesOwnListenEndpoint(connect: String, listen: String, isRefused: Bool) {
        let open = {
            try ZenohBindingConfiguration(mode: .router, connectEndpoints: [connect], listenEndpoints: [listen])
        }
        if isRefused {
            #expect(throws: ZenohBindingConfigurationError.connectsToItself) { try open() }
        } else {
            #expect(throws: Never.self) { try open() }
        }
    }

    @Test("peer mode still rejects malformed endpoint bytes")
    func peerRejectsInvalidEndpointBytes() {
        #expect(throws: ZenohBindingConfigurationError.invalidConnectEndpoint) {
            try ZenohBindingConfiguration(mode: .peer, connectEndpoints: ["tcp/router\n"])
        }
        #expect(throws: ZenohBindingConfigurationError.invalidConnectEndpoint) {
            try ZenohBindingConfiguration(mode: .peer, connectEndpoints: [String(repeating: "x", count: 513)])
        }
    }

    private static let security = ZenohLinkSecurity(
        authorityFile: "/certificates/ca.pem", certificateFile: "/certificates/host.pem",
        privateKeyFile: "/certificates/host.key", allowedNames: ["entry-a"]
    )

    @Test("without certificates, a host does not listen on a literal public address", arguments: [
        ("tcp/203.0.113.7:7447", true),
        ("tcp/[2001:db8::7]:7447", true),
        ("tcp/[::ffff:203.0.113.7]:7447", true),
        ("udp/203.0.113.7:7447", true),
        ("tcp/172.32.0.1:7447", true),
        ("tcp/172.31.0.1:7447", false),
        ("tcp/192.168.1.10:7447", false),
        ("tcp/169.254.1.1:7447", false),
        ("tcp/[fe80::1%eth0]:7447", false),
        ("tcp/[fd00::1]:7447", false),
        ("tcp/[::1]:7447", false),
        ("tcp/100.64.0.1:7447", false),
        ("udp/224.0.0.225:7447", false),
        ("udp/[ff02::1]:7447", false),
        ("tcp/0.0.0.0:7447", false),
        ("tcp/[::]:7447", false),
        ("tcp/entry.example:7447", false),
    ])
    func refusesUnencryptedPublicListener(endpoint: String, isRefused: Bool) throws(ZenohBindingConfigurationError) {
        if isRefused {
            #expect(throws: ZenohBindingConfigurationError.unencryptedPublicEndpoint) {
                try ZenohBindingConfiguration(mode: .router, listenEndpoints: [endpoint])
            }
        } else {
            _ = try ZenohBindingConfiguration(mode: .router, listenEndpoints: [endpoint])
        }
        // A connection to such an address opens nothing on this host.
        _ = try ZenohBindingConfiguration(connectEndpoints: [endpoint])
    }

    @Test("with certificates, TCP needs a literal private address", arguments: [
        ("quic/203.0.113.7:7447", nil),
        ("quic/entry.example:7447?prio=1", nil),
        ("tcp/192.168.1.10:7447", nil),
        ("tcp/localhost:7447", nil),
        ("tcp/0.0.0.0:7447", .unencryptedPublicEndpoint),
        ("tcp/100.64.0.1:7447", .unencryptedPublicEndpoint),
        ("tcp/entry.example:7447", .unencryptedPublicEndpoint),
        ("tcp/203.0.113.7:7447", .unencryptedPublicEndpoint),
        ("udp/192.168.1.10:7447", .unencryptedPublicEndpoint),
        ("udp/224.0.0.225:7447", .unencryptedPublicEndpoint),
        ("tls/entry.example:7447", .unsupportedTransport),
        ("quic/entry.example:7447#verify_name_on_connect=false", .endpointSettingsNotAllowed),
    ] as [(String, ZenohBindingConfigurationError?)])
    func endpointsWithCertificates(endpoint: String, error: ZenohBindingConfigurationError?) {
        for connects in [true, false] {
            let open = {
                try ZenohBindingConfiguration(
                    mode: .peer, connectEndpoints: connects ? [endpoint] : [],
                    listenEndpoints: connects ? [] : [endpoint], multicastScoutingEnabled: false,
                    security: Self.security
                )
            }
            if let error {
                #expect(throws: error) { try open() }
            } else {
                #expect(throws: Never.self) { try open() }
            }
        }
    }

    @Test("a peer with certificates and TCP does not look for hosts, because it would connect to all of them")
    func discoveryWithCertificates() throws(ZenohBindingConfigurationError) {
        let open = { (mode: ZenohBindingMode, endpoint: String, multicast: Bool, gossip: Bool)
            throws(ZenohBindingConfigurationError) in
            try ZenohBindingConfiguration(
                mode: mode, listenEndpoints: [endpoint], multicastScoutingEnabled: multicast,
                gossipScoutingEnabled: gossip, security: Self.security
            )
        }
        for (multicast, gossip) in [(true, false), (false, true)] {
            #expect(throws: ZenohBindingConfigurationError.unencryptedEndpointWithDiscovery) {
                try open(.peer, "tcp/192.168.1.10:7447", multicast, gossip)
            }
            _ = try open(.peer, "quic/[::]:7447", multicast, gossip)
            _ = try open(.router, "tcp/192.168.1.10:7447", multicast, gossip)
        }
        _ = try open(.peer, "tcp/192.168.1.10:7447", false, false)
    }

    @Test("a peer that looks for hosts needs their names, because Zenoh also accepts public certificates")
    func discoveryNeedsNames() throws(ZenohBindingConfigurationError) {
        let security = ZenohLinkSecurity(authorityFile: "ca", certificateFile: "host", privateKeyFile: "key")
        #expect(throws: ZenohBindingConfigurationError.discoveryNeedsAllowedNames) {
            try ZenohBindingConfiguration(mode: .peer, security: security)
        }
        #expect(throws: ZenohBindingConfigurationError.discoveryNeedsAllowedNames) {
            try ZenohBindingConfiguration(
                mode: .peer, multicastScoutingEnabled: false, gossipScoutingEnabled: true, security: security
            )
        }
        _ = try ZenohBindingConfiguration(mode: .peer, multicastScoutingEnabled: false, security: security)
        _ = try ZenohBindingConfiguration(mode: .router, listenEndpoints: ["quic/[::]:7447"], security: security)
        _ = try ZenohBindingConfiguration(mode: .peer, security: Self.security)
    }

    @Test("a QUIC connection needs a name or an IPv4 address")
    func literalIPv6() throws(ZenohBindingConfigurationError) {
        #expect(throws: ZenohBindingConfigurationError.unsupportedIPv6Endpoint) {
            try ZenohBindingConfiguration(connectEndpoints: ["quic/[2001:db8::7]:7447"], security: Self.security)
        }
        _ = try ZenohBindingConfiguration(
            mode: .router, listenEndpoints: ["quic/[2001:db8::7]:7447"], security: Self.security
        )
    }

    @Test("QUIC needs certificates, and TLS is not supported")
    func encryptedTransports() {
        #expect(throws: ZenohBindingConfigurationError.encryptionNeedsSecurity) {
            try ZenohBindingConfiguration(connectEndpoints: ["quic/entry.example:7447"])
        }
        #expect(throws: ZenohBindingConfigurationError.unsupportedTransport) {
            try ZenohBindingConfiguration(connectEndpoints: ["tls/entry.example:7447"])
        }
    }

    @Test("paths of certificates are plain text", arguments: ["", "a\"b", "a\\b", "a\nb", "a;b", "a?b", "a#b", String(repeating: "x", count: 1_025)])
    func refusesPath(path: String) {
        for index in 0..<3 {
            var paths = ["ca", "host", "key"]
            paths[index] = path
            let security = ZenohLinkSecurity(
                authorityFile: paths[0], certificateFile: paths[1], privateKeyFile: paths[2]
            )
            #expect(throws: ZenohBindingConfigurationError.invalidSecurityFile) {
                try ZenohBindingConfiguration(security: security)
            }
        }
    }

    @Test("an empty list of names is an error, because it could mean everybody or nobody")
    func allowedNames() throws(ZenohBindingConfigurationError) {
        let configuration = { (names: [String]?) throws(ZenohBindingConfigurationError) in
            try ZenohBindingConfiguration(security: ZenohLinkSecurity(
                authorityFile: "/Certificates of Zoë/ca", certificateFile: "host", privateKeyFile: "key",
                allowedNames: names
            ))
        }
        #expect(try configuration(nil).security?.allowedNames == nil)
        #expect(try configuration(["host-a", "Host B"]).security?.allowedNames == ["host-a", "Host B"])
        _ = try configuration((1...64).map { "host-\($0)" })
        for names in [[], [""], ["*"], ["ho\"st"], ["Zoë"], [String(repeating: "x", count: 65)],
                      (1...65).map { "host-\($0)" }] {
            #expect(throws: ZenohBindingConfigurationError.invalidAllowedName) { try configuration(names) }
        }
    }
}
#endif
