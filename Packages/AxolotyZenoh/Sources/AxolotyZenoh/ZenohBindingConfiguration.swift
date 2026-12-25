// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import AxolotyZenohCore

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

/// A specific validation failure in ``ZenohBindingConfiguration``.
public enum ZenohBindingConfigurationError: Error, Sendable, Equatable {
    /// A connect endpoint is empty, too long, or contains unsupported bytes, or
    /// client mode has none.
    case invalidConnectEndpoint
    /// A listen endpoint is empty, too long, or contains unsupported bytes, or
    /// router mode has none.
    case invalidListenEndpoint
    /// Client mode has listen endpoints, but a client accepts no connections.
    case listenEndpointsInClientMode
    /// There are more connect or listen endpoints than
    /// ``ZenohBindingConfiguration/maximumEndpointCount``.
    case tooManyEndpoints
    /// A connect endpoint leads to a listen endpoint of the same configuration.
    case connectsToItself
    /// The profile-key limit is outside the supported range.
    case maximumProfileKeyBytesOutOfRange
    /// The external-route limit is outside the supported range.
    case maximumExternalRoutesOutOfRange
    /// The receive key capacity is outside the supported range.
    case receiveKeyCapacityOutOfRange
    /// The receive payload capacity is outside the supported range.
    case receivePayloadCapacityOutOfRange
    /// The binding maximum payload size is outside the supported public range.
    case maximumPayloadBytesOutOfRange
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
    /// The largest Coaty profile key accepted by the binding, in UTF-8 bytes.
    public let maximumProfileKeyBytes: Int
    /// The maximum number of exact external routes tracked at once, in addition
    /// to two reserved profile-interest subscriptions.
    public let maximumExternalRoutes: Int
    /// The maximum key-expression size admitted from received frames, in bytes.
    public let receiveKeyCapacity: Int
    /// The maximum payload size admitted from received frames, in bytes.
    public let receivePayloadCapacity: Int
    /// The maximum payload size configured on the Zenoh session for both
    /// outbound publications and inbound façade admission, in bytes.
    public let maximumPayloadBytes: Int

    /// The most connect endpoints, and the most listen endpoints.
    public static let maximumEndpointCount = 4

    /// The client-mode endpoint used when the caller omits one.
    public static let defaultClientConnectEndpoint = "tcp/127.0.0.1:7447"

    /// Creates validated host Zenoh binding settings.
    ///
    /// When `connectEndpoints` is `nil`, client mode uses
    /// ``defaultClientConnectEndpoint`` and the other modes use none. When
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
    ///   - maximumProfileKeyBytes: Largest Coaty profile key accepted. Must be
    ///     in `1...256`.
    ///   - maximumExternalRoutes: Maximum exact external routes tracked in
    ///     addition to the two profile-interest subscriptions. Must be in
    ///     `1...maximumExternalRouteCapacity`.
    ///   - receiveKeyCapacity: Maximum admitted received key bytes. Must be in
    ///     `1...256`.
    ///   - receivePayloadCapacity: Maximum admitted received payload bytes.
    ///     Defaults to `maximumPayloadBytes` and must be in
    ///     `1...maximumPayloadBytes`.
    ///   - maximumPayloadBytes: Maximum session payload size in bytes.
    ///     Defaults to 2,048 bytes and must be in `1...8_388_608` (8 MiB).
    /// - Throws: A ``ZenohBindingConfigurationError`` identifying the invalid
    ///   setting.
    public init(
        mode: ZenohBindingMode = .client,
        connectEndpoints: [String]? = nil,
        listenEndpoints: [String] = [],
        multicastScoutingEnabled: Bool? = nil,
        gossipScoutingEnabled: Bool = false,
        maximumProfileKeyBytes: Int = 256,
        maximumExternalRoutes: Int = ZenohBindingConfiguration.maximumExternalRouteCapacity,
        receiveKeyCapacity: Int = ZenohFrameStorage.keyCapacity,
        receivePayloadCapacity: Int? = nil,
        maximumPayloadBytes: Int = ZenohBindingConfiguration.defaultPayloadCapacity
    ) throws(ZenohBindingConfigurationError) {
        try self.init(
            mode: mode,
            connectEndpoints: connectEndpoints,
            listenEndpoints: listenEndpoints,
            multicastScoutingEnabled: multicastScoutingEnabled,
            gossipScoutingEnabled: gossipScoutingEnabled,
            maximumProfileKeyBytes: maximumProfileKeyBytes,
            maximumExternalRoutes: maximumExternalRoutes,
            receiveKeyCapacity: receiveKeyCapacity,
            receivePayloadCapacity: receivePayloadCapacity,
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
        maximumProfileKeyBytes: Int = 256,
        maximumExternalRoutes: Int = ZenohBindingConfiguration.maximumExternalRouteCapacity,
        receiveKeyCapacity: Int = ZenohFrameStorage.keyCapacity,
        receivePayloadCapacity: Int? = nil,
        maximumPayloadBytes: Int = ZenohBindingConfiguration.qualificationReferencePayloadBytes
    ) throws(ZenohBindingConfigurationError) -> Self {
        try Self(
            mode: mode,
            connectEndpoints: connectEndpoints,
            listenEndpoints: listenEndpoints,
            multicastScoutingEnabled: multicastScoutingEnabled,
            gossipScoutingEnabled: gossipScoutingEnabled,
            maximumProfileKeyBytes: maximumProfileKeyBytes,
            maximumExternalRoutes: maximumExternalRoutes,
            receiveKeyCapacity: receiveKeyCapacity,
            receivePayloadCapacity: receivePayloadCapacity,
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
        maximumProfileKeyBytes: Int,
        maximumExternalRoutes: Int,
        receiveKeyCapacity: Int,
        receivePayloadCapacity: Int?,
        maximumPayloadBytes: Int,
        payloadUpperBound: Int
    ) throws(ZenohBindingConfigurationError) {
        let resolvedEndpoints = connectEndpoints ?? (mode == .client ? [Self.defaultClientConnectEndpoint] : [])
        let resolvedScouting = multicastScoutingEnabled ?? (mode != .client)
        try Self.validateEndpoints(mode: mode, connect: resolvedEndpoints, listen: listenEndpoints)
        guard (1...ZenohFrameStorage.keyCapacity).contains(maximumProfileKeyBytes) else {
            throw .maximumProfileKeyBytesOutOfRange
        }
        guard (1...Self.maximumExternalRouteCapacity).contains(maximumExternalRoutes) else {
            throw .maximumExternalRoutesOutOfRange
        }
        guard (1...ZenohFrameStorage.keyCapacity).contains(receiveKeyCapacity) else {
            throw .receiveKeyCapacityOutOfRange
        }
        guard (1...payloadUpperBound).contains(maximumPayloadBytes) else {
            throw .maximumPayloadBytesOutOfRange
        }
        let resolvedReceivePayloadCapacity = receivePayloadCapacity ?? maximumPayloadBytes
        guard (1...maximumPayloadBytes).contains(resolvedReceivePayloadCapacity) else {
            throw .receivePayloadCapacityOutOfRange
        }
        self.mode = mode
        self.connectEndpoints = resolvedEndpoints
        self.listenEndpoints = listenEndpoints
        self.multicastScoutingEnabled = resolvedScouting
        self.gossipScoutingEnabled = gossipScoutingEnabled
        self.maximumProfileKeyBytes = maximumProfileKeyBytes
        self.maximumExternalRoutes = maximumExternalRoutes
        self.receiveKeyCapacity = receiveKeyCapacity
        self.receivePayloadCapacity = resolvedReceivePayloadCapacity
        self.maximumPayloadBytes = maximumPayloadBytes
    }

    private static func validateEndpoints(
        mode: ZenohBindingMode, connect: [String], listen: [String]
    ) throws(ZenohBindingConfigurationError) {
        guard connect.count <= maximumEndpointCount, listen.count <= maximumEndpointCount else {
            throw .tooManyEndpoints
        }
        guard connect.allSatisfy(ZenohEndpoint.isWellFormed), mode != .client || !connect.isEmpty else {
            throw .invalidConnectEndpoint
        }
        guard mode != .client || listen.isEmpty else { throw .listenEndpointsInClientMode }
        guard listen.allSatisfy(ZenohEndpoint.isWellFormed), mode != .router || !listen.isEmpty else {
            throw .invalidListenEndpoint
        }
        let listeners = listen.map(ZenohEndpoint.init)
        guard !connect.map(ZenohEndpoint.init).contains(where: { target in
            listeners.contains { $0.accepts(target) }
        }) else {
            throw .connectsToItself
        }
    }
}
#endif
