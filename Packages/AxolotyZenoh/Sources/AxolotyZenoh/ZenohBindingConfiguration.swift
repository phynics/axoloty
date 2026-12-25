// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import AxolotyZenohCore

/// The connectivity mode supported by the host Zenoh binding.
public enum ZenohBindingMode: Sendable, Equatable {
    /// Connect to a Zenoh router.
    case client
    /// Connect directly to other Zenoh peers without a router.
    case peer
}

/// A specific validation failure in ``ZenohBindingConfiguration``.
public enum ZenohBindingConfigurationError: Error, Sendable, Equatable {
    /// The connect endpoint is empty, too long, or contains unsupported bytes.
    case invalidConnectEndpoint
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
    /// The router or peer endpoint, expressed as a Zenoh endpoint string.
    ///
    /// Client mode requires a non-empty endpoint. Peer mode accepts an empty
    /// endpoint and discovers peers through multicast scouting.
    public let connectEndpoint: String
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

    /// The client-mode endpoint used when the caller omits one.
    public static let defaultClientConnectEndpoint = "tcp/127.0.0.1:7447"

    /// Creates validated host Zenoh binding settings.
    ///
    /// When `connectEndpoint` is `nil`, client mode uses
    /// ``defaultClientConnectEndpoint`` and peer mode uses an empty endpoint
    /// for scouting discovery. When `multicastScoutingEnabled` is `nil`, client
    /// mode disables scouting and peer mode enables it.
    ///
    /// - Parameters:
    ///   - mode: Connectivity mode. Defaults to client mode.
    ///   - connectEndpoint: Router or peer endpoint. When supplied, it must
    ///     contain 0...512 non-space printable ASCII bytes (`0x21...0x7E`) and
    ///     must not contain `"` or `\\`. Client mode additionally requires at
    ///     least one byte.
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
        connectEndpoint: String? = nil,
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
            connectEndpoint: connectEndpoint,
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
        connectEndpoint: String? = nil,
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
            connectEndpoint: connectEndpoint,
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
        connectEndpoint: String?,
        multicastScoutingEnabled: Bool?,
        gossipScoutingEnabled: Bool,
        maximumProfileKeyBytes: Int,
        maximumExternalRoutes: Int,
        receiveKeyCapacity: Int,
        receivePayloadCapacity: Int?,
        maximumPayloadBytes: Int,
        payloadUpperBound: Int
    ) throws(ZenohBindingConfigurationError) {
        let resolvedEndpoint = connectEndpoint ?? Self.defaultConnectEndpoint(for: mode)
        let resolvedScouting = multicastScoutingEnabled ?? Self.defaultMulticastScouting(for: mode)
        let endpointBytes = Array(resolvedEndpoint.utf8)
        let endpointBounds = mode == .client ? 1...512 : 0...512
        guard endpointBounds.contains(endpointBytes.count),
              endpointBytes.allSatisfy({ (0x21...0x7E).contains($0) && $0 != 0x22 && $0 != 0x5C }) else {
            throw .invalidConnectEndpoint
        }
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
        self.connectEndpoint = resolvedEndpoint
        self.multicastScoutingEnabled = resolvedScouting
        self.gossipScoutingEnabled = gossipScoutingEnabled
        self.maximumProfileKeyBytes = maximumProfileKeyBytes
        self.maximumExternalRoutes = maximumExternalRoutes
        self.receiveKeyCapacity = receiveKeyCapacity
        self.receivePayloadCapacity = resolvedReceivePayloadCapacity
        self.maximumPayloadBytes = maximumPayloadBytes
    }

    private static func defaultConnectEndpoint(for mode: ZenohBindingMode) -> String {
        switch mode {
        case .client: defaultClientConnectEndpoint
        case .peer: ""
        }
    }

    private static func defaultMulticastScouting(for mode: ZenohBindingMode) -> Bool {
        switch mode {
        case .client: false
        case .peer: true
        }
    }
}
#endif
