// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Axoloty
internal import AxolotyZenohCore

/// The connectivity mode supported by the host Zenoh binding.
public enum ZenohBindingMode: Sendable, Equatable {
    /// Connect to one entry point at a time, and to another one when it is lost.
    ///
    /// Use it for a host that other hosts cannot connect to.
    case client
    /// Connect directly to other hosts on the same network.
    ///
    /// A peer does not forward messages between two other peers.
    case peer
    /// Be an entry point: accept connections on a fixed address and forward
    /// messages between the connected hosts.
    ///
    /// The application needs no separate `zenohd`.
    case router
}

/// Bounded host Zenoh runtime binding settings.
///
/// Zenoh's synchronous session-open API does not expose a meaningful deadline
/// that the binding can enforce without adding its own clock or background
/// task, so this configuration does not include a timeout. The default payload
/// limit remains 2,048 bytes to match the common communication environment.
/// Opt-in hosted configurations may raise ``maximumPayloadBytes`` up to 8 MiB
/// (`8 * 1024 * 1024` bytes); the façade allocates actual-length owned buffers
/// per queued sample instead of fixed per-slot arrays. The receive queue has a
/// fixed depth of 1,024 frames per subscription. Two façade subscriber slots are
/// reserved for profile-interest shapes.
/// ``maximumExternalRouteCapacity`` derives the remaining route slots from the
/// façade limit.
public struct ZenohBindingConfiguration: Sendable, Equatable {
    /// The common default payload limit in bytes (2,048).
    public static let defaultPayloadCapacity = ZenohFrameStorage.payloadCapacity
    /// The public hosted payload ceiling in bytes (8 MiB).
    public static let maximumHostedPayloadBytes = 8 * 1024 * 1024
    /// Internal ADR 0017 reference ceiling for qualification (64 MiB).
    static let qualificationReferencePayloadBytes = ZenohFrameStorage.hostedReferencePayloadCapacity
    /// The external-route capacity after reserving two profile-interest slots.
    public static let maximumExternalRouteCapacity = ZenohSession.maximumSubscriberCount - 2

    /// The supported Zenoh connectivity mode.
    public let mode: ZenohBindingMode
    /// The endpoints of other hosts, as Zenoh endpoint strings.
    ///
    /// A client uses one of them, and moves to another when it is lost. A peer or
    /// router connects to all of them and tries again when one is lost. Only one
    /// side of each pair of hosts may connect to the other.
    public let connectEndpoints: [String]
    /// The endpoints on which this host accepts connections.
    ///
    /// A peer without one listens on a port that the system chooses.
    public let listenEndpoints: [String]
    /// Whether Zenoh multicast scouting is enabled for peer discovery.
    public let multicastScoutingEnabled: Bool
    /// Whether peers tell each other about further peers (gossip).
    ///
    /// Without it, peers find each other by multicast scouting or by configured
    /// endpoints only.
    public let gossipScoutingEnabled: Bool
    /// The largest payload that the binding sends and receives, in bytes.
    ///
    /// The binding drops and counts a larger received payload.
    public let maximumPayloadBytes: Int

    /// The most connect endpoints, and the most listen endpoints.
    public static let maximumEndpointCount = 4

    /// The client-mode endpoint used when the caller omits one.
    static let defaultClientConnectEndpoint = "tcp/127.0.0.1:7447"

    /// Creates validated host Zenoh binding settings.
    ///
    /// When `connectEndpoints` is `nil`, client mode uses `tcp/127.0.0.1:7447`,
    /// a router on the same machine, and the other modes use none. When
    /// `multicastScoutingEnabled` is `nil`, client mode disables scouting and the
    /// other modes enable it.
    ///
    /// - Parameters:
    ///   - mode: Connectivity mode. Defaults to client mode.
    ///   - connectEndpoints: Endpoints of other hosts, at most four. Each must
    ///     contain 1...512 non-space printable ASCII bytes (`0x21...0x7E`) and
    ///     must not contain `"` or `\\`. Client mode requires at least one.
    ///   - listenEndpoints: Endpoints that accept connections, at most four, with
    ///     the same rules. Router mode requires at least one. Client mode
    ///     refuses them.
    ///   - multicastScoutingEnabled: Whether Zenoh multicast scouting is
    ///     enabled. Defaults to the mode's discovery default.
    ///   - gossipScoutingEnabled: Whether peers tell each other about further
    ///     peers. Off by default, because it can delay the first links by about
    ///     10 seconds.
    ///   - maximumPayloadBytes: Maximum session payload size in bytes.
    ///     Defaults to 2,048 bytes and must be in `1...8_388_608` (8 MiB).
    /// - Throws: `AxolotyError.invalidConfiguration(option:reason:)`, where
    ///   `option` is the name of the invalid setting.
    public init(
        mode: ZenohBindingMode = .client,
        connectEndpoints: [String]? = nil,
        listenEndpoints: [String] = [],
        multicastScoutingEnabled: Bool? = nil,
        gossipScoutingEnabled: Bool = false,
        maximumPayloadBytes: Int = ZenohBindingConfiguration.defaultPayloadCapacity
    ) throws(AxolotyError) {
        try self.init(
            mode: mode,
            connectEndpoints: connectEndpoints,
            listenEndpoints: listenEndpoints,
            multicastScoutingEnabled: multicastScoutingEnabled,
            gossipScoutingEnabled: gossipScoutingEnabled,
            maximumPayloadBytes: maximumPayloadBytes,
            payloadUpperBound: Self.maximumHostedPayloadBytes
        )
    }

    static func qualificationReference(
        mode: ZenohBindingMode = .client,
        connectEndpoints: [String]? = nil,
        listenEndpoints: [String] = [],
        multicastScoutingEnabled: Bool? = nil,
        gossipScoutingEnabled: Bool = false,
        maximumPayloadBytes: Int = ZenohBindingConfiguration.qualificationReferencePayloadBytes
    ) throws(AxolotyError) -> Self {
        try Self(
            mode: mode,
            connectEndpoints: connectEndpoints,
            listenEndpoints: listenEndpoints,
            multicastScoutingEnabled: multicastScoutingEnabled,
            gossipScoutingEnabled: gossipScoutingEnabled,
            maximumPayloadBytes: maximumPayloadBytes,
            payloadUpperBound: Self.qualificationReferencePayloadBytes
        )
    }

    private init(
        mode: ZenohBindingMode,
        connectEndpoints: [String]?,
        listenEndpoints: [String],
        multicastScoutingEnabled: Bool?,
        gossipScoutingEnabled: Bool,
        maximumPayloadBytes: Int,
        payloadUpperBound: Int
    ) throws(AxolotyError) {
        let resolvedEndpoints = connectEndpoints ?? (mode == .client ? [Self.defaultClientConnectEndpoint] : [])
        let resolvedScouting = multicastScoutingEnabled ?? (mode != .client)
        try Self.validateEndpoints(mode: mode, connect: resolvedEndpoints, listen: listenEndpoints)
        guard (1...payloadUpperBound).contains(maximumPayloadBytes) else {
            throw .invalidConfiguration(option: "maximumPayloadBytes", reason: "must be in 1...\(payloadUpperBound)")
        }
        self.mode = mode
        self.connectEndpoints = resolvedEndpoints
        self.listenEndpoints = listenEndpoints
        self.multicastScoutingEnabled = resolvedScouting
        self.gossipScoutingEnabled = gossipScoutingEnabled
        self.maximumPayloadBytes = maximumPayloadBytes
    }

    private static func validateEndpoints(
        mode: ZenohBindingMode, connect: [String], listen: [String]
    ) throws(AxolotyError) {
        for (option, endpoints) in [("connectEndpoints", connect), ("listenEndpoints", listen)] {
            guard endpoints.count <= maximumEndpointCount else {
                throw .invalidConfiguration(option: option, reason: "can have at most \(maximumEndpointCount) endpoints")
            }
            guard endpoints.allSatisfy(ZenohEndpoint.isWellFormed) else {
                throw .invalidConfiguration(
                    option: option,
                    reason: "each must contain 1...512 printable ASCII bytes excluding quote and backslash"
                )
            }
        }
        guard mode != .client || !connect.isEmpty else {
            throw .invalidConfiguration(option: "connectEndpoints", reason: "client mode needs at least one endpoint")
        }
        guard mode != .client || listen.isEmpty else {
            throw .invalidConfiguration(
                option: "listenEndpoints", reason: "client mode accepts no connections; use peer or router mode"
            )
        }
        guard mode != .router || !listen.isEmpty else {
            throw .invalidConfiguration(option: "listenEndpoints", reason: "router mode needs at least one endpoint")
        }
        let listeners = listen.map(ZenohEndpoint.init)
        guard !connect.map(ZenohEndpoint.init).contains(where: { target in
            listeners.contains { $0.accepts(target) }
        }) else {
            throw .invalidConfiguration(
                option: "connectEndpoints",
                reason: "an endpoint leads to a listen endpoint of the same configuration"
            )
        }
    }
}
#endif
