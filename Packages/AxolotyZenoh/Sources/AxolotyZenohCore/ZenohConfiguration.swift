// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import AxolotyWire

/// The connectivity mode for a Zenoh session.
public enum ZenohMode: Equatable {
    /// Connect to routers, using scouting if no endpoint is supplied.
    case client
    /// Connect directly to other peers.
    case peer
}

/// Bounded, borrowed settings used to open a Zenoh session.
///
/// Endpoint bytes are read only during `ZenohSession.open(configuration:)`.
/// Keep their backing storage alive through that synchronous call.
public struct ZenohConfiguration {
    /// The Zenoh connectivity mode.
    public var mode: ZenohMode
    /// Optional borrowed printable-ASCII endpoint bytes.
    public var connectEndpoint: ByteSlice?
    /// Whether Zenoh multicast scouting is enabled.
    public var multicastScoutingEnabled: Bool
    /// Maximum encoded payload length in bytes supported in both directions.
    public var maximumPayloadBytes: Int

    /// Creates a session configuration.
    ///
    /// - Parameters:
    ///   - mode: Connectivity mode. Defaults to client mode.
    ///   - connectEndpoint: Optional borrowed endpoint bytes.
    ///   - multicastScoutingEnabled: Whether multicast scouting is enabled.
    ///   - maximumPayloadBytes: Maximum payload length in bytes. Defaults to
    ///     ``ZenohFrameStorage/payloadCapacity`` (2,048 bytes).
    public init(
        mode: ZenohMode = .client,
        connectEndpoint: ByteSlice? = nil,
        multicastScoutingEnabled: Bool = false,
        maximumPayloadBytes: Int = ZenohFrameStorage.payloadCapacity
    ) {
        self.mode = mode
        self.connectEndpoint = connectEndpoint
        self.multicastScoutingEnabled = multicastScoutingEnabled
        self.maximumPayloadBytes = maximumPayloadBytes
    }
}
#endif
