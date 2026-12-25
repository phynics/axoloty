// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol

import AxolotyWire

/// An owned, sendable failure reported by a runtime transport.
///
/// Transport adapters convert foreign errors into this value before invoking
/// the runtime failure callback. The code is stable for programmatic handling;
/// the detail is a human-readable description of the observed failure.
public struct RuntimeTransportFailure: Error, Equatable, Sendable {
    /// The stable runtime category for this failure.
    public let code: AxolotyError.RuntimeErrorCode
    /// A human-readable description of the observed failure.
    public let detail: String

    /// Creates an owned transport failure.
    ///
    /// - Parameters:
    ///   - code: Stable runtime category for this failure.
    ///   - detail: Human-readable description of the observed failure.
    public init(code: AxolotyError.RuntimeErrorCode, detail: String) {
        self.code = code
        self.detail = detail
    }
}

/// Optional features supported by a transport adapter.
///
/// Failure reporting, route classification, and ordered effects are required
/// by ``AxolotyRuntimeTransport``. This set reports only features that an
/// adapter may omit. The value must remain unchanged for the lifetime of one
/// transport instance.
public struct RuntimeTransportCapabilities: OptionSet, Sendable {
    /// The adapter can install a broker-owned last-will publication.
    public static let lastWill = Self(rawValue: 1 << 0)
    /// The adapter reports recovery after a recoverable transport failure.
    public static let recoveryNotifications = Self(rawValue: 1 << 1)
    /// The adapter records receive, publish, session, and subscription counters.
    public static let activityCounters = Self(rawValue: 1 << 2)
    /// The adapter manages bounded namespace-wide profile subscriptions.
    public static let profileInterest = Self(rawValue: 1 << 3)
    /// The adapter manages exact external-route subscriptions.
    public static let externalRouteSubscriptions = Self(rawValue: 1 << 4)

    /// The encoded optional-feature set.
    public let rawValue: UInt8

    /// Creates a transport capability set from its bit representation.
    ///
    /// - Parameter rawValue: Bits for the optional transport features.
    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }
}

/// An owned MQTT-compatible last-will publication supplied at transport start.
///
/// The runtime builds this message from its lifecycle identity. A transport
/// may install it on its connection, or ignore it when its carrier has no
/// last-will feature.
public struct RuntimeTransportLastWill: Sendable, Equatable {
    /// The exact route on which the broker publishes the will.
    public let topic: String
    /// The copied payload published by the broker.
    public let payload: [UInt8]

    /// Creates a bounded transport last-will publication.
    ///
    /// - Parameters:
    ///   - topic: A nonempty route within the wire route limit.
    ///   - payload: Owned payload bytes within the wire payload limit.
    /// - Throws: ``AxolotyError/invalidArgument(argument:reason:)`` when a
    ///   value exceeds the wire bounds or the topic is empty.
    public init(topic: String, payload: [UInt8]) throws(AxolotyError) {
        try self.init(topic: topic, payload: payload, maximumPayloadBytes: WireBufferConfig.maxPayloadSize)
    }

    init(topic: String, payload: [UInt8], maximumPayloadBytes: Int) throws(AxolotyError) {
        try validateRuntimeTransportMessage(
            route: topic, payload: payload, routeArgument: "topic", maximumPayloadBytes: maximumPayloadBytes
        )
        self.topic = topic
        self.payload = payload
    }
}

/// A transport boundary for the host runtime.
///
/// Implementations own networking and invoke `receive` only with copied,
/// bounded frame data. The runtime never exposes borrowed wire views through
/// this protocol. Runtime effects arrive serially and are bounded by the
/// runtime's reported payload capacity and `WireBufferConfig.maxTopicLength`.
public protocol AxolotyRuntimeTransport: AnyObject, Sendable {
    /// The immutable optional features supported by this adapter.
    var capabilities: RuntimeTransportCapabilities { get }
    /// The single wire profile this binding carries.
    ///
    /// Each binding selects exactly one profile at composition time; the
    /// runtime never negotiates or switches profiles per message.
    var wireProfile: WireProfile { get }
    /// The largest encoded payload in bytes this adapter sends and receives.
    ///
    /// The value must not change. The adapter must enforce it on receive.
    /// Startup fails if the runtime's payload limit is larger. The default is
    /// `WireBufferConfig.maxPayloadSize`. It says nothing about the limits of
    /// a broker or a peer.
    var maximumPayloadBytes: Int { get }

    /// Starts the transport and installs the owned-frame receive callback.
    ///
    /// Callbacks may arrive on transport-owned threads. The adapter must copy
    /// and bound every route and payload before invoking `receive`. If
    /// ``RuntimeTransportCapabilities/lastWill`` is absent, the adapter must
    /// ignore `lastWill`.
    ///
    /// - Parameters:
    ///   - receive: Callback for copied inbound frames.
    ///   - lastWill: Optional publication for an unclean disconnect.
    /// - Throws: ``AxolotyError`` when startup fails.
    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
        lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError)

    /// Installs a callback for failures after startup has completed.
    ///
    /// The callback is invoked with an owned ``RuntimeTransportFailure`` and
    /// may be called from a transport event-loop thread. Every adapter must
    /// report post-start failures through this callback. Wrap foreign errors
    /// before invoking it and do not retain borrowed protocol data.
    ///
    /// - Parameter handler: Callback invoked with each post-start failure.
    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async

    /// Installs a callback when a transport that reported a recoverable failure is ready again.
    ///
    /// Implementations that advertise
    /// ``RuntimeTransportCapabilities/recoveryNotifications`` must invoke this
    /// callback after recovery. Other adapters may ignore it.
    ///
    /// The runtime handles losses and recoveries in the order in which the
    /// adapter calls the two handlers, so report a loss before its recovery.
    /// A recovery that arrives while the runtime is running has no effect.
    ///
    /// - Parameter handler: Callback invoked after the failure episode recovers.
    func setRecoveryHandler(_ handler: @escaping @Sendable () -> Void) async

    /// Installs the runtime-owned bounded sink for transport activity counters.
    ///
    /// Adapters that advertise ``RuntimeTransportCapabilities/activityCounters``
    /// update the sink from their serialized or synchronized paths. Other
    /// adapters may ignore it.
    ///
    /// - Parameter diagnostics: Shared fixed-size counter sink.
    func setDiagnostics(_ diagnostics: RuntimeTransportDiagnostics) async

    /// Applies one owned transport effect in protocol action order.
    ///
    /// - Parameter effect: A finished publication, or an exact external-route
    ///   lifecycle effect. Routes arrive resolved; the transport supplies no
    ///   profile knowledge to address them. Adapters that do not advertise
    ///   ``RuntimeTransportCapabilities/externalRouteSubscriptions`` must reject
    ///   external-route effects with an unsupported-capability error. The
    ///   runtime awaits each effect before offering the next one; adapters must
    ///   preserve that order when applying effects to their carrier.
    /// - Throws: ``AxolotyError`` when the effect cannot be applied. The
    ///   runtime treats a failed publication as a lost connection. A failed
    ///   external-route effect only drops that route: afterwards the runtime
    ///   assumes that the adapter holds no reference for it.
    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError)

    /// Stops the transport and releases its callbacks.
    ///
    /// This operation is idempotent. After it returns, the adapter must not
    /// invoke a callback installed by the runtime, and no connection may
    /// outlive the call. An in-flight ``start(receive:lastWill:)`` must have
    /// settled and any connection it created must be closed, so a connect that
    /// completes after its caller was cancelled cannot leave an unowned
    /// connection behind. A later ``start(receive:lastWill:)`` remains valid;
    /// the adapter may restart on the same instance after this call.
    ///
    /// The runtime can call this while ``perform(_:)`` or
    /// ``deactivateProfileInterest(namespace:)`` is still in flight. Closing
    /// the connection must make that call return or throw, because the runtime
    /// waits for it before it finishes its own shutdown.
    ///
    /// The wait is bounded by the carrier, not by a start deadline. The MQTT
    /// adapter can wait up to `connectionTimeoutMS` for its TCP connect plus
    /// `operationTimeoutMS` for CONNACK. Each is 10 seconds by default.
    ///
    /// Callers must serialize start and stop on one adapter instance. The host
    /// runtime does so through its lifecycle actor.
    func stop() async

    /// Activates interest in the profile namespace before identity is advertised.
    ///
    /// Adapters that do not advertise
    /// ``RuntimeTransportCapabilities/profileInterest`` may ignore this call.
    ///
    /// - Parameter namespace: The runtime's immutable Coaty namespace.
    /// - Throws: ``AxolotyError`` when the interest cannot be declared.
    func activateProfileInterest(namespace: String) async throws(AxolotyError)

    /// Deactivates interest in the profile namespace during graceful shutdown.
    ///
    /// Adapters that do not advertise
    /// ``RuntimeTransportCapabilities/profileInterest`` may ignore this call.
    ///
    /// - Parameter namespace: The namespace previously activated.
    /// - Throws: ``AxolotyError`` when the interest cannot be removed.
    func deactivateProfileInterest(namespace: String) async throws(AxolotyError)

    /// Classifies an association route using binding-owned knowledge.
    ///
    /// The borrowed route is valid only for this synchronous call. The
    /// transport must not retain it or impose a profile-wide route grammar.
    /// The default classifies every nonempty route as Coaty traffic. Adapters
    /// that advertise ``RuntimeTransportCapabilities/externalRouteSubscriptions``
    /// must classify their active external routes as
    /// `ProtocolRouteClassification.external`.
    func classifyRoute(_ route: ByteSlice) -> ProtocolRouteClassification
}

/// A transport that holds received frames back until the runtime has room.
///
/// The runtime fails when its ingress queue overflows. A transport with its own
/// receive queue can take frames from that queue only as fast as the runtime
/// processes them, so a burst does not end the runtime.
@_spi(AxolotyRuntimeAdapter)
public protocol RuntimePacedTransport: AxolotyRuntimeTransport {
    /// Installs the function that reports the free room. Called before the start.
    ///
    /// - Parameter room: Returns how many more frames to pass on now. It is
    ///   synchronous and safe to call from any thread.
    func setReceiveRoom(_ room: @escaping @Sendable () -> Int) async
}

/// The open connections of a transport to other hosts.
@_spi(AxolotyRuntimeAdapter)
public struct RuntimeTransportLinks: Equatable, Sendable {
    /// The number of open connections.
    public let count: Int
    /// Whether a connection was opened since the last report. The other host may
    /// have missed earlier messages, so the runtime repeats its announcements and
    /// open Discover requests.
    public let hasNewLink: Bool

    /// Creates a report.
    ///
    /// - Parameters:
    ///   - count: The number of open connections.
    ///   - hasNewLink: Whether a connection was opened since the last report.
    public init(count: Int, hasNewLink: Bool) {
        self.count = count
        self.hasNewLink = hasNewLink
    }
}

/// A transport that knows its connections to other hosts.
@_spi(AxolotyRuntimeAdapter)
public protocol RuntimeLinkReportingTransport: AxolotyRuntimeTransport {
    /// Installs the function that takes link reports. Called before the start.
    ///
    /// The transport calls it when the number changes or a new link appears, also
    /// when the number is then the same. A new session starts with no links.
    ///
    /// - Parameter handler: Takes a report. It is synchronous, returns at once and
    ///   is safe to call from any thread.
    func setLinkHandler(_ handler: @escaping @Sendable (RuntimeTransportLinks) -> Void) async
}

/// One start of a host. A host that starts again has another epoch.
@_spi(AxolotyRuntimeAdapter)
public struct RuntimeHostStart: Sendable, Hashable {
    /// The source identity of the host.
    public let sourceID: UUID16
    /// The owner epoch in the presence leases of this start.
    public let ownerEpoch: UInt32

    /// Creates the identity of one start.
    ///
    /// - Parameters:
    ///   - sourceID: The source identity of the host.
    ///   - ownerEpoch: The owner epoch in its presence leases.
    public init(sourceID: UUID16, ownerEpoch: UInt32) {
        self.sourceID = sourceID
        self.ownerEpoch = ownerEpoch
    }
}

/// What a transport learned about other hosts that declare that they are alive.
@_spi(AxolotyRuntimeAdapter)
public enum RuntimeLivelinessChange: Sendable, Equatable {
    /// The host is alive.
    case appeared(RuntimeHostStart)
    /// The host is gone, or a connection to it was replaced.
    case disappeared(RuntimeHostStart)
    /// Changes were lost. A host that disappeared can be alive again.
    case unknown
}

/// A transport that can declare that this host is alive, and that notices when
/// another one is gone (ADR 0024).
@_spi(AxolotyRuntimeAdapter)
public protocol RuntimeLivelinessReportingTransport: AxolotyRuntimeTransport {
    /// Installs what the transport declares and who takes the changes. Called
    /// before the start, and only by a runtime with presence.
    ///
    /// The transport declares it in each session, at the latest when
    /// `activateProfileInterest(namespace:)` returns.
    ///
    /// - Parameters:
    ///   - host: The start of this host.
    ///   - handler: Takes a change, also one of this host. It is synchronous,
    ///     returns at once and is safe to call from any thread.
    func setLiveliness(
        of host: RuntimeHostStart, handler: @escaping @Sendable (RuntimeLivelinessChange) -> Void
    ) async
}

/// A transport that cannot stop reading, but can wait for a short time before it
/// passes on a frame. MQTT is one.
///
/// Such a wait also holds up what the transport sends. ``RuntimePacedTransport``
/// is for a transport that can wait without a limit.
package protocol RuntimeBrieflyWaitingTransport: AxolotyRuntimeTransport {
    /// Installs the function that reports a full queue. Called before the start.
    ///
    /// - Parameter isFull: Returns whether to wait before the next frame. The
    ///   runtime always takes the waiting frames, also while handlers run, so
    ///   this ends soon unless the runtime is blocked. It is synchronous and
    ///   safe to call from any thread.
    func setIngressFullCheck(_ isFull: @escaping @Sendable () -> Bool) async
}

public extension AxolotyRuntimeTransport {
    /// Does nothing for transports that do not report asynchronous recovery.
    ///
    /// - Parameter handler: Recovery callback supplied by the runtime.
    func setRecoveryHandler(_ handler: @escaping @Sendable () -> Void) async { _ = handler }
    /// Does nothing for transports that do not report activity counters.
    ///
    /// - Parameter diagnostics: Runtime-owned counter sink.
    func setDiagnostics(_ diagnostics: RuntimeTransportDiagnostics) async { _ = diagnostics }
    /// Does nothing for transports without separately managed profile interest.
    ///
    /// - Parameter namespace: The runtime's Coaty namespace, unused.
    func activateProfileInterest(namespace: String) async throws(AxolotyError) {}
    /// Does nothing for transports without separately managed profile interest.
    ///
    /// - Parameter namespace: The runtime's Coaty namespace, unused.
    func deactivateProfileInterest(namespace: String) async throws(AxolotyError) {}

    /// Uses the sealed `coaty/3` JSON profile for a binding that does not
    /// override its wire selection.
    var wireProfile: WireProfile { .coaty3JSON }
    /// Carries payloads up to the common 2,048-byte limit.
    var maximumPayloadBytes: Int { WireBufferConfig.maxPayloadSize }
    /// Classifies every nonempty route as Coaty traffic.
    ///
    /// - Parameter route: A borrowed association route.
    /// - Returns: ``ProtocolRouteClassification/unrelated`` for an empty
    ///   route, otherwise ``ProtocolRouteClassification/coaty``.
    func classifyRoute(_ route: ByteSlice) -> ProtocolRouteClassification {
        route.length == 0 ? .unrelated : .coaty
    }
}
