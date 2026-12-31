// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyProtocol
import AxolotyWire
import Foundation
import Synchronization

/// Host MQTT connection settings for ``MQTTBinding``.
public struct MQTTBindingConfiguration: Sendable, Equatable {
    /// Broker host name or address.
    public let host: String
    /// Broker TCP port.
    public let port: UInt16
    /// Enables TLS in the underlying MQTT client.
    public let usesTLS: Bool
    /// Optional broker credentials.
    public let username: String?
    /// Optional broker password.
    public let password: String?
    /// Maximum time to wait for the broker to report an online state.
    public let connectionTimeoutMS: UInt32
    /// Maximum time to wait for a broker answer (CONNACK, SUBACK, UNSUBACK,
    /// PINGRESP) before failing the operation.
    ///
    /// Without this bound the underlying client waits for an acknowledgement
    /// forever. A broker that disappears without resetting the connection --
    /// a restarted broker whose socket is left half-open -- then wedges any
    /// operation awaiting an acknowledgement, including the
    /// `deactivateProfileInterest(namespace:)` that opens a reconnect. That hang is
    /// unrecoverable: no reconnect can run while it is pending.
    ///
    /// - Note: This also bounds the answer to a keepalive ping. The binding
    ///   sends a ping 25 seconds after the connection opens and 25 seconds
    ///   after each answer, with or without other traffic. When an answer does
    ///   not arrive in time, the binding reports a lost connection and the
    ///   runtime enters `.reconnecting`. It thus finds a broker that vanished
    ///   without closing the connection within 25 seconds plus this timeout.
    ///   Use a larger value for a slow link: a ping and its answer can wait
    ///   behind a large payload.
    public let operationTimeoutMS: UInt32
    /// Largest Coaty profile topic admitted before runtime validation, at most
    /// ``WireBufferConfig/maxTopicLength``.
    public let maximumProfileTopicBytes: Int
    /// Maximum exact external compatibility routes the binding will track
    /// and subscribe to simultaneously.
    public let maximumExternalRoutes: Int
    /// Largest encoded payload admitted on publish or receive, excluding topic
    /// and MQTT packet overhead.
    public let maximumPayloadBytes: Int

    static let maximumPublicPayloadBytes = 8 * 1024 * 1024
    static let qualificationReferencePayloadBytes = 64 * 1024 * 1024
    static let qualificationOversizedProbePayloadBytes = qualificationReferencePayloadBytes + 1

    /// Creates a bounded MQTT binding configuration.
    ///
    /// - Parameters:
    ///   - host: Broker host name or address.
    ///   - port: Broker TCP port.
    ///   - usesTLS: Enables TLS in the underlying MQTT client.
    ///   - username: Optional broker credentials.
    ///   - password: Optional broker password.
    ///   - connectionTimeoutMS: Maximum time to wait for the broker to
    ///     report an online state. Also limits the TCP connect, which
    ///     ``MQTTBinding/stop()`` waits for. Must be in `1...120000`.
    ///   - operationTimeoutMS: Maximum time to wait for a broker
    ///     acknowledgement or the answer to a keepalive ping. Must be in
    ///     `1...120000`.
    ///   - maximumProfileTopicBytes: Largest Coaty profile topic admitted
    ///     before runtime validation. Must be in `1...65536`. Values above
    ///     ``WireBufferConfig/maxTopicLength`` (256) are stored as that limit.
    ///   - maximumExternalRoutes: Maximum exact external compatibility
    ///     routes tracked simultaneously. Must be in `1...64`.
    /// - Throws: ``AxolotyError/invalidArgument(argument:reason:)`` when any
    ///   parameter is outside its bounds.
    public init(
        host: String = "localhost",
        port: UInt16 = 1883,
        usesTLS: Bool = false,
        username: String? = nil,
        password: String? = nil,
        connectionTimeoutMS: UInt32 = 10_000,
        operationTimeoutMS: UInt32 = 10_000,
        maximumProfileTopicBytes: Int = WireBufferConfig.maxTopicLength,
        maximumExternalRoutes: Int = 64
    ) throws {
        guard !host.isEmpty, port > 0 else {
            throw AxolotyError.invalidArgument(argument: "broker", reason: "host and port are required")
        }
        guard connectionTimeoutMS > 0, connectionTimeoutMS <= 120_000 else {
            throw AxolotyError.invalidArgument(
                argument: "connectionTimeoutMS",
                reason: "must be in 1...120000"
            )
        }
        guard operationTimeoutMS > 0, operationTimeoutMS <= 120_000 else {
            throw AxolotyError.invalidArgument(
                argument: "operationTimeoutMS",
                reason: "must be in 1...120000"
            )
        }
        guard maximumProfileTopicBytes > 0, maximumProfileTopicBytes <= 65_536 else {
            throw AxolotyError.invalidArgument(
                argument: "maximumProfileTopicBytes",
                reason: "must be in 1...65536"
            )
        }
        guard maximumExternalRoutes > 0, maximumExternalRoutes <= 64 else {
            throw AxolotyError.invalidArgument(
                argument: "maximumExternalRoutes",
                reason: "must be in 1...64"
            )
        }
        self.host = host
        self.port = port
        self.usesTLS = usesTLS
        self.username = username
        self.password = password
        self.connectionTimeoutMS = connectionTimeoutMS
        self.operationTimeoutMS = operationTimeoutMS
        self.maximumProfileTopicBytes = min(maximumProfileTopicBytes, WireBufferConfig.maxTopicLength)
        self.maximumExternalRoutes = maximumExternalRoutes
        self.maximumPayloadBytes = WireBufferConfig.maxPayloadSize
    }

    /// Creates an MQTT binding configuration with an explicit payload limit.
    ///
    /// Existing 1.x initializers retain the common 2,048-byte default. Use this
    /// initializer to opt into a narrower bound or hosted payloads up to 8 MiB.
    ///
    /// - Parameters:
    ///   - maximumPayloadBytes: Largest encoded payload in bytes, in
    ///     `1...8_388_608` (8 MiB).
    ///   - base: Existing connection, timeout, topic, and external-route settings.
    /// - Throws: ``AxolotyError/invalidArgument(argument:reason:)`` when
    ///   `maximumPayloadBytes` is outside `1...8_388_608`.
    public init(
        maximumPayloadBytes: Int,
        base: MQTTBindingConfiguration
    ) throws(AxolotyError) {
        guard (1...Self.maximumPublicPayloadBytes).contains(maximumPayloadBytes) else {
            throw AxolotyError.invalidArgument(
                argument: "maximumPayloadBytes",
                reason: "must be in 1...\(Self.maximumPublicPayloadBytes)"
            )
        }
        self.init(validatedPayloadBytes: maximumPayloadBytes, base: base)
    }

    init(
        qualificationMaximumPayloadBytes: Int,
        base: MQTTBindingConfiguration
    ) throws(AxolotyError) {
        // Allow one byte above the 64 MiB reference so in-process qualification
        // tests can inject a 64 MiB + 1 frame from a peer binding.
        guard (1...Self.qualificationOversizedProbePayloadBytes).contains(qualificationMaximumPayloadBytes) else {
            throw AxolotyError.invalidArgument(
                argument: "maximumPayloadBytes",
                reason: "must be in 1...\(Self.qualificationOversizedProbePayloadBytes)"
            )
        }
        self.init(validatedPayloadBytes: qualificationMaximumPayloadBytes, base: base)
    }

    private init(validatedPayloadBytes: Int, base: MQTTBindingConfiguration) {
        self.host = base.host
        self.port = base.port
        self.usesTLS = base.usesTLS
        self.username = base.username
        self.password = base.password
        self.connectionTimeoutMS = base.connectionTimeoutMS
        self.operationTimeoutMS = base.operationTimeoutMS
        self.maximumProfileTopicBytes = base.maximumProfileTopicBytes
        self.maximumExternalRoutes = base.maximumExternalRoutes
        self.maximumPayloadBytes = validatedPayloadBytes
    }
}

/// MQTT transport binding used by the structured host runtime.
///
/// The binding owns only transport concerns. It copies every callback payload
/// before handing it to ``AxolotyRuntime`` and never parses protocol families.
public final class MQTTBinding: AxolotyRuntimeTransport {
    /// Optional transport features implemented by this MQTT adapter.
    public var capabilities: RuntimeTransportCapabilities {
        [.lastWill, .activityCounters, .profileInterest, .externalRouteSubscriptions]
    }

    /// The Coaty Core Profile 3 JSON profile carried by MQTT.
    public var wireProfile: WireProfile { .coaty3JSON }

    /// Immutable maximum encoded payload in bytes admitted in both directions.
    public let maximumPayloadBytes: Int

    private struct State {
        var started = false
        var activeNamespace: String?
        var transportEpoch: UInt64 = 0
        var externalRoutes: [ExternalRouteRecord] = []
        var diagnostics: RuntimeTransportDiagnostics?
        var hasOpenedSession = false

        /// Ends the epoch, so that work of the previous one has no effect.
        mutating func beginEpoch() {
            transportEpoch &+= 1
            activeNamespace = nil
            externalRoutes.removeAll(keepingCapacity: true)
        }

        func reportActiveExternalSubscriptions() {
            diagnostics?.setActiveExternalSubscriptions(UInt64(externalRoutes.count { $0.state == .subscribed }))
        }
    }

    private let state = Mutex(State())
    private let client: any RuntimeMQTTClientAdapter
    private let delegate: RuntimeMQTTDelegate
    private let connectionTimeoutMS: UInt32
    private let maximumProfileTopicBytes: Int
    private let maximumExternalRoutes: Int

    /// Creates a binding backed by the repository's MQTTNIO implementation.
    public init(configuration: MQTTBindingConfiguration) throws {
        let delegate = RuntimeMQTTDelegate(operationTimeoutMS: configuration.operationTimeoutMS)
        self.delegate = delegate
        self.connectionTimeoutMS = configuration.connectionTimeoutMS
        self.maximumProfileTopicBytes = configuration.maximumProfileTopicBytes
        self.maximumExternalRoutes = configuration.maximumExternalRoutes
        self.maximumPayloadBytes = configuration.maximumPayloadBytes
        self.client = try RuntimeMQTTClient(configuration: configuration, delegate: delegate)
    }

    /// Creates a binding with an injected adapter for in-process tests.
    ///
    /// This initializer is internal. It preserves the public production
    /// initializer and keeps the callback delegate and transport ownership
    /// boundaries identical to the broker-backed path.
    init(
        configuration: MQTTBindingConfiguration,
        client: any RuntimeMQTTClientAdapter,
        delegate: RuntimeMQTTDelegate
    ) {
        self.delegate = delegate
        self.connectionTimeoutMS = configuration.connectionTimeoutMS
        self.maximumProfileTopicBytes = configuration.maximumProfileTopicBytes
        self.maximumExternalRoutes = configuration.maximumExternalRoutes
        self.maximumPayloadBytes = configuration.maximumPayloadBytes
        self.client = client
    }

    /// Starts the broker connection with an optional lifecycle last will.
    ///
    /// The runtime supplies the will after it has resolved its namespace and
    /// identity. Keeping it out of ``MQTTBindingConfiguration`` avoids
    /// constructing a connection before that lifecycle data exists.
    public func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
        lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {
        if let lastWill, lastWill.payload.count > maximumPayloadBytes {
            throw AxolotyError.invalidArgument(
                argument: "payload",
                reason: "must not exceed \(maximumPayloadBytes) bytes"
            )
        }
        let admission = state.withLock { state -> UInt64? in
            guard !state.started else { return nil }
            state.started = true
            state.beginEpoch()
            return state.transportEpoch
        }
        guard let attemptEpoch = admission else {
            throw AxolotyError.runtime(code: .notStarted, reason: "MQTT binding is already started")
        }
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                if let diagnostics = state.withLock({ $0.diagnostics }) {
                    delegate.setFailureObserver { diagnostics.recordSessionFailure() }
                }
                delegate.setReceive { [weak self] topic, payload, nowMS in
                    self?.admitInbound(topic: topic, payload: payload, nowMS: nowMS, receive: receive)
                }
                delegate.setOversizedReceive { [weak self] topic, payloadByteCount in
                    self?.admitOversizedInbound(topic: topic, payloadByteCount: payloadByteCount)
                }
                delegate.setStartContinuation(continuation)
                delegate.armStartTimeout(milliseconds: connectionTimeoutMS)
                client.connect(will: lastWill)
            }
            let bookkeeping = state.withLock { state -> (RuntimeTransportDiagnostics?, Bool)? in
                // Stop may have advanced the epoch after resuming this start.
                // A stopped binding must not record a session for it.
                guard state.transportEpoch == attemptEpoch else { return nil }
                let reconnect = state.hasOpenedSession
                state.hasOpenedSession = true
                return (state.diagnostics, reconnect)
            }
            guard let (sink, isReconnect) = bookkeeping else {
                throw AxolotyError.runtime(code: .cancelled, reason: "MQTT binding stopped during start")
            }
            sink?.recordSessionOpen()
            if isReconnect { sink?.recordReconnect() }
        } catch {
            // A concurrent stop or a newer start may already own the binding.
            // Touching its callback, connection, or epoch here would clobber
            // that attempt, so a superseded start only reports its failure.
            let isCurrentAttempt = state.withLock { $0.transportEpoch == attemptEpoch }
            guard isCurrentAttempt else {
                throw error as? AxolotyError
                    ?? AxolotyError.network(error: error, reason: "MQTT connection failed")
            }
            let sink = state.withLock { $0.diagnostics }
            sink?.recordSessionFailure()
            state.withLock { state in
                state.started = false
                state.beginEpoch()
            }
            await client.disconnect()
            delegate.clearReceive()
            delegate.clearFailureObserver()
            throw error as? AxolotyError ?? AxolotyError.network(error: error, reason: "MQTT connection failed")
        }
    }

    /// Forwards post-start transport failures to the owning runtime.
    ///
    /// - Parameter handler: The runtime's transport-failure callback.
    public func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async {
        delegate.setFailureHandler(handler)
    }

    /// Stores the function that reports a full ingress queue.
    ///
    /// - Parameter isFull: Returns whether to wait before the next frame.
    package func setIngressFullCheck(_ isFull: @escaping @Sendable () -> Bool) async {
        delegate.setIngressFullCheck(isFull)
    }

    /// Stores the runtime-owned transport counter sink.
    ///
    /// - Parameter diagnostics: Shared fixed-size counter sink. The binding
    ///   also records MQTT session failures into it.
    public func setDiagnostics(_ diagnostics: RuntimeTransportDiagnostics) async {
        state.withLock { $0.diagnostics = diagnostics }
        delegate.setFailureObserver { diagnostics.recordSessionFailure() }
        delegate.setLossObserver { diagnostics.recordPossibleLoss($0) }
    }

    /// Applies one transport effect in the order produced by the protocol.
    ///
    /// - Parameter effect: A finished publication, or an exact external-route
    ///   lifecycle effect. The route arrives resolved.
    /// - Throws: ``AxolotyError/runtime(code:reason:)`` when the binding is not
    ///   started, or an ``AxolotyError`` wrapping the MQTT failure when the
    ///   publication or subscription change fails.
    public func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        guard state.withLock({ $0.started }) else {
            throw AxolotyError.runtime(code: .notStarted, reason: "MQTT binding is not started")
        }
        switch effect {
        case .publish(let message):
            guard message.payload.count <= maximumPayloadBytes else {
                throw AxolotyError.invalidArgument(
                    argument: "payload",
                    reason: "must not exceed \(maximumPayloadBytes) bytes"
                )
            }
            do {
                try await client.publish(topic: message.route, payload: message.payload)
                let sink = state.withLock { $0.diagnostics }
                sink?.recordPublishedFrame()
            } catch {
                throw AxolotyError.network(error: error, reason: "MQTT publication failed")
            }
        case .externalRouteActivated(let transition):
            try Self.validateExternalRoute(transition.route)
            try await activateExternalRoute(transition.route)
        case .externalRouteDeactivated(let transition):
            try Self.validateExternalRoute(transition.route)
            try await deactivateExternalRoute(transition.route)
        }
    }

    /// Stops the MQTT connection and releases callback admission.
    ///
    /// The adapter's disconnect closes any connection and waits for an
    /// in-flight connect attempt, so a connect that completes after its start
    /// caller was failed cannot leave an unowned connection behind.
    ///
    /// - Note: The host runtime serializes start and stop on one binding. A
    ///   caller that drives the binding directly must do the same; stop clears
    ///   callbacks only while it still owns the transport epoch.
    public func stop() async {
        let stopEpoch = state.withLock { state -> UInt64 in
            state.started = false
            state.beginEpoch()
            state.reportActiveExternalSubscriptions()
            return state.transportEpoch
        }
        delegate.failStart(AxolotyError.runtime(code: .cancelled, reason: "MQTT binding stopped while connecting"))
        await client.disconnect()
        let stillOwnsStop = state.withLock { $0.transportEpoch == stopEpoch && !$0.started }
        guard stillOwnsStop else { return }
        delegate.clearReceive()
        delegate.clearFailureHandler()
        delegate.clearFailureObserver()
    }

    /// Activates the closed profile's bounded MQTT wildcard subscriptions.
    ///
    /// - Parameter namespace: The runtime's immutable Coaty namespace.
    /// - Throws: ``AxolotyError/runtime(code:reason:)`` with
    ///   `subscriptionFailed` and the refused filter when the broker refuses a
    ///   subscription, or ``AxolotyError/network(error:reason:)`` when a
    ///   subscription fails.
    public func activateProfileInterest(namespace: String) async throws(AxolotyError) {
        state.withLock { $0.activeNamespace = namespace }
        do {
            try await subscribeProfile(RuntimeTopicBuilder.subscribeAllOneWayTopics(namespace: namespace))
            // Request/reply filters (for example `UPD::com.example.Type` and
            // `CLL:operation`) are encoded in the event-type topic segment.
            // MQTT wildcards match complete segments, so a family-specific
            // `UPD/+`-style filter would not match those suffixed event types.
            // The correlated shape has exactly three segments after the
            // namespace; subscribe once to that bounded shape and let
            // ProtocolProcessor enforce the closed capability set.
            try await subscribeProfile(RuntimeTopicBuilder.subscribeAllCorrelatedTopics(namespace: namespace))
        } catch {
            state.withLock { state in
                if state.activeNamespace == namespace { state.activeNamespace = nil }
            }
            throw error
        }
    }

    private func subscribeProfile(_ filter: String) async throws(AxolotyError) {
        let isGranted: Bool
        do {
            isGranted = try await client.subscribe(filter)
        } catch {
            throw AxolotyError.network(error: error, reason: "MQTT profile subscription failed")
        }
        guard isGranted else {
            throw AxolotyError.runtime(
                code: .subscriptionFailed,
                reason: "MQTT broker refused the subscription to \(filter)"
            )
        }
    }

    /// Deactivates the profile's MQTT subscriptions during shutdown/reconnect.
    ///
    /// - Parameter namespace: The namespace previously activated.
    /// - Throws: ``AxolotyError/network(error:reason:)`` when an unsubscribe fails.
    public func deactivateProfileInterest(namespace: String) async throws(AxolotyError) {
        let routes = state.withLock { state -> [String] in
            let routes = state.externalRoutes.map(\.topic)
            state.beginEpoch()
            state.reportActiveExternalSubscriptions()
            return routes
        }
        var firstError: Error?
        for route in routes {
            do { try await client.unsubscribe(route) }
            catch { if firstError == nil { firstError = error } }
        }
        do { try await client.unsubscribe(RuntimeTopicBuilder.subscribeAllOneWayTopics(namespace: namespace)) }
        catch { if firstError == nil { firstError = error } }
        do { try await client.unsubscribe(RuntimeTopicBuilder.subscribeAllCorrelatedTopics(namespace: namespace)) }
        catch { if firstError == nil { firstError = error } }
        if let firstError {
            throw AxolotyError.network(error: firstError, reason: "MQTT subscription removal failed")
        }
    }

    /// Classifies the binding's exact external compatibility route.
    public func classifyRoute(_ route: ByteSlice) -> ProtocolRouteClassification {
        let namespace = state.withLock { $0.activeNamespace }
        return Self.classify(
            route,
            activeNamespace: namespace,
            maximumProfileTopicLength: maximumProfileTopicBytes
        )
    }

    /// The one rule for an exact external route, used by
    /// ``classifyRoute(_:)`` and before every subscription change.
    ///
    /// ``ExternalIoRoute`` checks the portable grammar. This adds what MQTT
    /// needs: no `+` or `#`, no noncharacter and no `$share/` filter, because
    /// a broker can close the connection for those, and no `coaty/3/` topic,
    /// which belongs to the profile.
    ///
    /// - Parameter route: UTF-8 bytes for an exact external MQTT topic.
    /// - Throws: ``AxolotyError/invalidArgument(argument:reason:)`` if the
    ///   bytes are not a bounded, exact route admitted by this MQTT adapter.
    private static func validateExternalRoute(_ route: [UInt8]) throws(AxolotyError) {
        // `String(bytes:encoding:)` drops a leading byte order mark, which would
        // make the checks below see a shorter route than the broker gets.
        let string = String(decoding: route, as: UTF8.self)
        guard string.utf8.elementsEqual(route) else {
            throw AxolotyError.invalidArgument(argument: "route", reason: "must be valid UTF-8")
        }
        _ = try ExternalIoRoute(string)
        guard !route.contains(0x23), !route.contains(0x2B),
              !string.unicodeScalars.contains(where: { $0.properties.isNoncharacterCodePoint }),
              !route.starts(with: "$share/".utf8), !route.starts(with: "coaty/3/".utf8) else {
            throw AxolotyError.invalidArgument(
                argument: "route",
                reason: "is not admissible by the MQTT external-route policy"
            )
        }
    }

    /// Determines what ``activateExternalRoute(_:)`` must do for one exact
    /// external route, given the current table and configured bound.
    ///
    /// This is a pure decision step (no locking, no I/O) so the caller's
    /// error attribution can be exercised directly by tests: the returned
    /// failure always names the one condition that was actually observed --
    /// the binding not being started, an existing record mid-transition, or
    /// the table being genuinely at capacity -- rather than a cause inferred
    /// after the fact from unrelated state.
    ///
    /// - Parameters:
    ///   - topic: The exact route topic being activated.
    ///   - started: Whether the owning binding is currently started.
    ///   - routes: The external route table, mutated in place on success.
    ///   - capacity: The configured maximum number of tracked routes.
    ///   - transportEpoch: The binding's current transport epoch, stamped
    ///     onto any newly created record.
    /// - Returns: `.success` with the record epoch and whether a new broker
    ///   subscription must be issued, or `.failure` with the ``AxolotyError``
    ///   that reports the exact cause.
    static func resolveExternalRouteActivation(
        topic: String,
        started: Bool,
        routes: inout [ExternalRouteRecord],
        capacity: Int,
        transportEpoch: UInt64
    ) -> Result<(epoch: UInt64, shouldSubscribe: Bool), AxolotyError> {
        guard started else {
            return .failure(AxolotyError.runtime(code: .notStarted, reason: "MQTT binding is not started"))
        }
        if let index = routes.firstIndex(where: { $0.topic == topic }) {
            guard routes[index].state == .subscribed else {
                return .failure(AxolotyError.runtime(
                    code: .subscriptionFailed,
                    reason: "MQTT external route is transitioning and cannot be activated"
                ))
            }
            routes[index].referenceCount += 1
            return .success((routes[index].epoch, false))
        }
        guard routes.count < capacity else {
            return .failure(AxolotyError.runtime(code: .capacityExceeded, reason: "MQTT external route table is full"))
        }
        let epoch = transportEpoch
        routes.append(ExternalRouteRecord(
            topic: topic,
            referenceCount: 1,
            state: .subscribing,
            epoch: epoch
        ))
        return .success((epoch, true))
    }

    private func activateExternalRoute(_ route: [UInt8]) async throws(AxolotyError) {
        let topic = String(decoding: route, as: UTF8.self)
        let action: Result<(epoch: UInt64, shouldSubscribe: Bool), AxolotyError> = state.withLock { state in
            Self.resolveExternalRouteActivation(
                topic: topic,
                started: state.started,
                routes: &state.externalRoutes,
                capacity: maximumExternalRoutes,
                transportEpoch: state.transportEpoch
            )
        }
        let resolved = try action.get()
        guard resolved.shouldSubscribe else { return }
        let failure: AxolotyError
        do {
            if try await client.subscribe(topic) {
                state.withLock { state in
                    guard resolved.epoch == state.transportEpoch,
                          let index = state.externalRoutes.firstIndex(where: {
                              $0.topic == topic && $0.epoch == resolved.epoch
                          }) else { return }
                    state.externalRoutes[index].state = .subscribed
                    state.reportActiveExternalSubscriptions()
                }
                return
            }
            failure = .runtime(
                code: .subscriptionFailed,
                reason: "MQTT broker refused the subscription to \(topic)"
            )
        } catch {
            failure = .network(error: error, reason: "MQTT external route subscription failed")
            // The broker may have the subscription although its answer was late.
            if await client.reportUnresponsiveBroker(), state.withLock({ resolved.epoch == $0.transportEpoch }) {
                try? await client.unsubscribe(topic)
            }
        }
        state.withLock { state in
            state.externalRoutes.removeAll { $0.topic == topic && $0.epoch == resolved.epoch }
            state.reportActiveExternalSubscriptions()
        }
        throw failure
    }

    /// Releases one reference, and unsubscribes with the last one.
    ///
    /// Without an acknowledgement the broker may still have the subscription or
    /// not. The record is dropped in both cases, so that the next activation
    /// subscribes again. Until then, frames for the route are not admitted.
    private func deactivateExternalRoute(_ route: [UInt8]) async throws(AxolotyError) {
        let topic = String(decoding: route, as: UTF8.self)
        let action = state.withLock { state -> (epoch: UInt64, shouldUnsubscribe: Bool)? in
            guard let index = state.externalRoutes.firstIndex(where: { $0.topic == topic }) else { return nil }
            guard state.externalRoutes[index].state == .subscribed else { return nil }
            if state.externalRoutes[index].referenceCount > 1 {
                state.externalRoutes[index].referenceCount -= 1
                return (state.externalRoutes[index].epoch, false)
            }
            state.externalRoutes[index].state = .unsubscribing
            return (state.externalRoutes[index].epoch, true)
        }
        guard let action, action.shouldUnsubscribe else { return }
        defer {
            state.withLock { state in
                state.externalRoutes.removeAll { $0.topic == topic && $0.epoch == action.epoch }
                state.reportActiveExternalSubscriptions()
            }
        }
        do {
            try await client.unsubscribe(topic)
        } catch {
            await client.reportUnresponsiveBroker()
            throw AxolotyError.network(error: error, reason: "MQTT external route unsubscription failed")
        }
    }

    private enum InboundAdmission {
        case profile
        case externalIo
    }

    private func admitInbound(
        topic: String,
        payload: [UInt8],
        nowMS: UInt32,
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void
    ) {
        let frame = state.withLock { state -> RuntimeInboundFrame? in
            guard let admission = classifyInbound(topic: topic, payloadCount: payload.count, state: state) else {
                return nil
            }
            switch admission {
            case .profile:
                return .profile(route: topic, payload: payload, nowMS: nowMS)
            case .externalIo:
                return .externalIo(route: topic, payload: payload, nowMS: nowMS)
            }
        }
        if let frame { receive(frame) }
    }

    private func admitOversizedInbound(topic: String, payloadByteCount: Int) {
        guard payloadByteCount > maximumPayloadBytes else { return }
        state.withLock { state in
            _ = classifyInbound(topic: topic, payloadCount: payloadByteCount, state: state)
        }
    }

    private func classifyInbound(topic: String, payloadCount: Int, state: State) -> InboundAdmission? {
        guard state.started else {
            state.diagnostics?.recordReceiveDrop()
            return nil
        }
        let bytes = Array(topic.utf8)
        if bytes.count > maximumProfileTopicBytes, bytes.starts(with: "coaty/3/".utf8) {
            state.diagnostics?.recordOversizedSample()
            return nil
        }
        if Self.isActiveProfile(
            bytes,
            namespace: state.activeNamespace,
            maximumTopicLength: maximumProfileTopicBytes
        ) {
            guard payloadCount <= maximumPayloadBytes else {
                state.diagnostics?.recordOversizedSample()
                return nil
            }
            state.diagnostics?.recordReceivedFrame()
            return .profile
        }
        guard state.externalRoutes.contains(where: {
            $0.state == .subscribed && $0.epoch == state.transportEpoch && $0.topic == topic
        }) else {
            state.diagnostics?.recordReceiveDrop()
            return nil
        }
        guard payloadCount <= maximumPayloadBytes else {
            state.diagnostics?.recordOversizedSample()
            return nil
        }
        state.diagnostics?.recordReceivedFrame()
        return .externalIo
    }

    private static func isActiveProfile(
        _ bytes: [UInt8],
        namespace: String?,
        maximumTopicLength: Int
    ) -> Bool {
        guard let namespace else { return false }
        return bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return false }
            let view = TopicView(topicBytes: base, length: buffer.count)
            guard (try? view.validate(maximumTopicLength: maximumTopicLength)) != nil,
                  let actualNamespace = view.namespaceLevel else { return false }
            return actualNamespace.utf8Equals(namespace)
        }
    }

    private static func classify(
        _ route: ByteSlice,
        activeNamespace: String?,
        maximumProfileTopicLength: Int
    ) -> ProtocolRouteClassification {
        let bytes = (0..<route.length).compactMap { route.byte(at: $0) }
        guard bytes.starts(with: "coaty/3/".utf8) else {
            return (try? validateExternalRoute(bytes)) == nil ? .unrelated : .external
        }
        return bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return .unrelated }
            let view = TopicView(topicBytes: base, length: buffer.count)
            guard (try? view.validate(maximumTopicLength: maximumProfileTopicLength)) != nil,
                  let namespace = activeNamespace,
                  view.namespaceLevel?.utf8Equals(namespace) == true,
                  let eventType = view.eventType else { return .unrelated }
            return Self.staticStringEquals(eventType.wireCode, "IOV") ? .coaty : .unrelated
        }
    }

    private static func staticStringEquals(_ value: StaticString, _ literal: StaticString) -> Bool {
        guard value.utf8CodeUnitCount == literal.utf8CodeUnitCount else { return false }
        for index in 0..<value.utf8CodeUnitCount where value.utf8Start[index] != literal.utf8Start[index] {
            return false
        }
        return true
    }
}

enum ExternalRouteSubscriptionState: Sendable, Equatable {
    case subscribing, subscribed, unsubscribing
}

struct ExternalRouteRecord: Sendable, Equatable {
    let topic: String
    var referenceCount: Int
    var state: ExternalRouteSubscriptionState
    let epoch: UInt64
}

final class RuntimeMQTTDelegate: RuntimeMQTTClientDelegate {
    private struct State {
        var receive: (@Sendable (String, [UInt8], UInt32) -> Void)?
        var oversizedReceive: (@Sendable (String, Int) -> Void)?
        var startContinuation: CheckedContinuation<Void, Error>?
        var startTimeoutTask: Task<Void, Never>?
        var isIngressFull: (@Sendable () -> Bool)?
        /// The wait of the present stall reached its limit.
        var hasGivenUpWaiting = false
        var failure: (@Sendable (RuntimeTransportFailure) -> Void)?
        var failureObserver: (@Sendable () -> Void)?
        var lossObserver: (@Sendable (UInt64) -> Void)?
    }

    private let state = Mutex(State())
    private let ingressWaitLimit: DispatchTimeInterval

    /// - Parameter operationTimeoutMS: Time that the answer to a ping may take.
    ///   The wait for a full ingress queue stays below it.
    init(operationTimeoutMS: UInt32 = 10_000) {
        ingressWaitLimit = .milliseconds(Int(min(2_000, operationTimeoutMS / 2)))
    }

    func setIngressFullCheck(_ isFull: @escaping @Sendable () -> Bool) {
        state.withLock { $0.isIngressFull = isFull }
    }

    func setReceive(_ receive: @escaping @Sendable (String, [UInt8], UInt32) -> Void) {
        state.withLock { $0.receive = receive }
    }

    func setOversizedReceive(_ handler: @escaping @Sendable (String, Int) -> Void) {
        state.withLock { $0.oversizedReceive = handler }
    }

    func clearReceive() {
        state.withLock {
            $0.receive = nil
            $0.oversizedReceive = nil
        }
    }

    func setStartContinuation(_ continuation: CheckedContinuation<Void, Error>) {
        state.withLock { $0.startContinuation = continuation }
    }

    func armStartTimeout(milliseconds: UInt32) {
        let timeoutTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(Int64(milliseconds)))
                self?.failStart(AxolotyError.runtime(
                    code: .brokerUnavailable,
                    reason: "MQTT broker did not become online before the connection deadline"
                ))
            } catch {
                // Completion cancels the timer; cancellation is expected.
            }
        }
        state.withLock {
            $0.startTimeoutTask?.cancel()
            $0.startTimeoutTask = timeoutTask
        }
    }

    func runtimeMQTTClientDidBecomeOnline() {
        finishStart(.success(()))
    }

    func runtimeMQTTClientDidBecomeOffline() {
        let error = AxolotyError.runtime(
            code: .brokerUnavailable,
            reason: "MQTT broker connection failed before the runtime became online"
        )
        if !finishStart(.failure(error)) { emitFailure(error) }
    }

    func runtimeMQTTClientDidFail(_ error: Error) {
        if !finishStart(.failure(error)) { emitFailure(error) }
    }

    func failStart(_ error: Error) {
        finishStart(.failure(error))
    }

    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) {
        state.withLock { $0.failure = handler }
    }

    func clearFailureHandler() {
        state.withLock { $0.failure = nil }
    }

    func setFailureObserver(_ observer: @escaping @Sendable () -> Void) {
        state.withLock { $0.failureObserver = observer }
    }

    func clearFailureObserver() {
        state.withLock { $0.failureObserver = nil }
    }

    func setLossObserver(_ observer: @escaping @Sendable (UInt64) -> Void) {
        state.withLock { $0.lossObserver = observer }
    }

    func runtimeMQTTClientMayHaveLost(_ count: UInt64) {
        state.withLock { $0.lossObserver }?(count)
    }

    private func emitFailure(_ error: Error) {
        let (callback, observer) = state.withLock { ($0.failure, $0.failureObserver) }
        observer?()
        let wrapped = error as? AxolotyError ?? AxolotyError.caught(error)
        let code: AxolotyError.RuntimeErrorCode
        if case let .runtime(runtimeCode, _) = wrapped {
            code = runtimeCode
        } else {
            code = .brokerUnavailable
        }
        callback?(RuntimeTransportFailure(code: code, detail: wrapped.userFriendlyMessage))
    }

    @discardableResult
    private func finishStart(_ result: Result<Void, Error>) -> Bool {
        let (continuation, timeoutTask): (CheckedContinuation<Void, Error>?, Task<Void, Never>?) = state.withLock { state in
            let continuation = state.startContinuation
            let timeoutTask = state.startTimeoutTask
            state.startContinuation = nil
            state.startTimeoutTask = nil
            return (continuation, timeoutTask)
        }
        timeoutTask?.cancel()
        guard let continuation else { return false }
        switch result {
        case .success:
            continuation.resume()
        case let .failure(error):
            continuation.resume(throwing: error)
        }
        return true
    }

    /// Waits while the ingress queue of the runtime is full, so that the broker
    /// keeps the next messages.
    ///
    /// MQTTNIO cannot stop reading. This blocks its event loop, which belongs to
    /// this binding only, so sends and pings wait too. A stall therefore waits
    /// once, up to the limit. If the queue is still full, the frames pass, and
    /// the runtime fails when the queue overflows.
    private func waitForIngress() {
        guard let isFull = state.withLock({ $0.isIngressFull }) else { return }
        guard isFull() else {
            state.withLock { $0.hasGivenUpWaiting = false }
            return
        }
        guard !state.withLock({ $0.hasGivenUpWaiting }) else { return }
        let deadline = DispatchTime.now() + ingressWaitLimit
        while isFull() {
            guard DispatchTime.now() < deadline else {
                state.withLock { $0.hasGivenUpWaiting = true }
                return
            }
            Thread.sleep(forTimeInterval: 0.000_5)
        }
    }

    func runtimeMQTTClientDidReceive(topic: String, payload: [UInt8]) {
        waitForIngress()
        let callback = state.withLock { $0.receive }
        callback?(
            topic,
            payload,
            UInt32(truncatingIfNeeded: DispatchTime.now().uptimeNanoseconds / 1_000_000)
        )
    }

    func runtimeMQTTClientDidReceiveOversized(topic: String, payloadByteCount: Int) {
        let callback = state.withLock { $0.oversizedReceive }
        callback?(topic, payloadByteCount)
    }
}

extension MQTTBinding: RuntimeBrieflyWaitingTransport {}

private enum RuntimeTopicBuilder {
    static func subscribeAllOneWayTopics(namespace: String) -> String {
        "coaty/3/\(namespace)/+/+"
    }

    static func subscribeAllCorrelatedTopics(namespace: String) -> String {
        "coaty/3/\(namespace)/+/+/+"
    }
}
