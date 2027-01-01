// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyProtocol
import AxolotyWire
import Foundation

struct RuntimePresencePublicationToken: Sendable, Equatable {
    let sourceID: UUID16
    let objectID: UUID16
    let transportEpoch: UInt64
    let batchID: UInt64
}

enum RuntimeQueuedTransportEffect: Sendable {
    case publish(OwnedProtocolPublication)
    /// A handler's reply in the room for replies, because the queue was full.
    case reservedReply(OwnedProtocolPublication)
    case typedIoPublication(OwnedProtocolPublication, token: RuntimeTypedIoPublicationToken)
    case presencePublication(OwnedProtocolPublication, token: RuntimePresencePublicationToken, completesBatch: Bool)
    case externalRouteActivated(OwnedExternalRouteTransition)
    case externalRouteDeactivated(OwnedExternalRouteTransition, isRelease: Bool = false)

    var isRelease: Bool {
        if case .externalRouteDeactivated(_, let release) = self { return release }
        return false
    }

    var isReservedReply: Bool {
        if case .reservedReply = self { return true }
        return false
    }

    var isReplayable: Bool {
        switch self {
        case .publish(let publication): return publication.routingKey.capability.isOneWay
        case .typedIoPublication: return true
        // The processor discarded these associations at reset. Soft recovery
        // releases only references that actually reached the old transport.
        case .presencePublication, .externalRouteActivated, .externalRouteDeactivated: return false
        // A reply answers one request, which the reset forgot.
        case .reservedReply: return false
        }
    }

    var isPublication: Bool {
        switch self {
        case .publish, .reservedReply, .typedIoPublication, .presencePublication: return true
        case .externalRouteActivated, .externalRouteDeactivated: return false
        }
    }

    /// Resolves this effect against `namespace` and `profile` into a transport effect.
    ///
    /// Publications carry a routing key and a target until this point; the
    /// route is synthesized here so every transport receives finished bytes.
    func transportEffect(namespace: String, profile: WireProfile, maximumPayloadBytes: Int = WireBufferConfig.maxPayloadSize) throws(AxolotyError) -> RuntimeTransportEffect {
        switch self {
        case let .publish(publication), let .reservedReply(publication),
             let .typedIoPublication(publication, _), let .presencePublication(publication, _, _):
            return .publish(try RuntimeOutboundMessage(publication, namespace: namespace, profile: profile, maximumPayloadBytes: maximumPayloadBytes))
        case let .externalRouteActivated(transition): return .externalRouteActivated(transition)
        case let .externalRouteDeactivated(transition, _): return .externalRouteDeactivated(transition)
        }
    }
}

extension RuntimeOutboundMessage {
    /// Resolves a publication's target into a finished route.
    init(_ publication: OwnedProtocolPublication, namespace: String, profile: WireProfile, maximumPayloadBytes: Int = WireBufferConfig.maxPayloadSize) throws(AxolotyError) {
        switch publication.target {
        case let .profile(eventTypeFilter, filterKind):
            try self.init(
                route: try CoatyRoute.route(
                    for: publication.routingKey,
                    namespace: namespace,
                    eventTypeFilter: eventTypeFilter,
                    eventTypeFilterKind: filterKind,
                    profile: profile
                ),
                payload: publication.payload, maximumPayloadBytes: maximumPayloadBytes
            )
        case let .associationRoute(route, kind):
            guard kind != .unrelated else {
                throw AxolotyError.invalidArgument(
                    argument: "route",
                    reason: "unrelated routes cannot be published"
                )
            }
            try self.init(route: String(decoding: route, as: UTF8.self), payload: publication.payload, maximumPayloadBytes: maximumPayloadBytes)
        }
    }
}

/// Host runtime facade backed by one private protocol executor.
///
/// The executor owns the only mutable `ProtocolProcessor` instance. Inbound
/// transport data is copied before it enters the actor, and normalized actions
/// are copied before they are dispatched to application handlers.
public final class AxolotyRuntime: Sendable {
    let executor: ProtocolExecutor

    /// Creates a stopped runtime from an immutable definition.
    public init(definition: RuntimeDefinition, transport: AxolotyRuntimeTransport) {
        self.executor = ProtocolExecutor(
            definition: definition,
            transport: transport,
            presence: RuntimePresenceEnvironment()
        )
    }

    package init(
        definition: RuntimeDefinition,
        transport: AxolotyRuntimeTransport,
        presence environment: RuntimePresenceEnvironment
    ) {
        self.executor = ProtocolExecutor(definition: definition, transport: transport, presence: environment)
    }

    /// The executor-backed typed IO capability.
    public var io: RuntimeIO { RuntimeIO(executor: executor) }

    /// Starts the runtime transport and protocol executor.
    ///
    /// The runtime does not replace a connection that is lost later. Call
    /// ``reconnect()``, or use ``start(reconnect:)``.
    public func start() async throws {
        if let failure = await executor.start() {
            throw failure
        }
    }

    /// Starts the runtime, and restores a connection that is lost later.
    ///
    /// Use this when the runtime lives longer than one call, for example in a
    /// service object. ``withRunning(reconnect:_:)`` applies the same policy and
    /// also closes the runtime for you.
    ///
    /// The first connection is not repeated: if it fails, this throws. After a
    /// loss, the attempts continue until one succeeds or the runtime stops. A
    /// transport that reports its own recovery gets about 10 seconds for it
    /// before the first attempt. Read ``states()`` to follow the connection.
    ///
    /// ```swift
    /// try await runtime.start(reconnect: .backoff())
    /// for await state in await runtime.states() {
    ///     showConnected(state == .running)
    /// }
    /// ```
    ///
    /// - Parameter reconnect: What to do when the connection is lost.
    /// - Throws: The start failure, as for ``start()``.
    public func start(reconnect: RuntimeReconnectPolicy) async throws {
        try await start(reconnect: reconnect, timing: RuntimeReconnectTiming())
    }

    func start(reconnect: RuntimeReconnectPolicy, timing: RuntimeReconnectTiming) async throws {
        let automatic = RuntimeAutomaticReconnect(policy: reconnect, timing: timing)
        if let failure = await executor.start(reconnect: automatic) { throw failure }
    }

    /// Runs the runtime until a caller invokes ``stop()``. Task cancellation
    /// requests the same graceful stop and is consumed after cleanup. The
    /// transport remains owned by the runtime for the duration of this call.
    ///
    /// A lost connection does not end this call and is not replaced. Call
    /// ``reconnect()``, or use ``withRunning(reconnect:_:)``.
    public func run() async throws {
        var stopOnExit = false
        defer {
            if stopOnExit {
                await stop()
            }
        }
        do {
            try await withTaskCancellationHandler(operation: {
                try await start()
            }, onCancel: {
                Task { await self.stop() }
            })
            stopOnExit = true
            _ = await executor.waitForTermination()
            try Task.checkCancellation()
            if let failure = await executor.terminalFailure() {
                throw AxolotyError.runtime(code: failure.0, reason: failure.1)
            }
        } catch is CancellationError {
            stopOnExit = true
        } catch {
            if Task.isCancelled {
                stopOnExit = true
                return
            }
            if await state() == .failed {
                stopOnExit = true
            }
            throw error
        }
    }

    /// Stops the runtime. Stopping is idempotent.
    ///
    /// A running runtime first sends the messages it already accepted, then
    /// withdraws its advertisements and closes the transport. If that takes
    /// more than 5 seconds, it closes the transport without finishing and
    /// emits one `transportFailed` diagnostic with the number of messages not
    /// sent. A runtime that is reconnecting has no session to send on, so it
    /// reports the messages that wait for the reconnect as not sent.
    public func stop() async {
        await executor.stop()
    }

    /// Permanently closes the runtime and finishes its streams.
    public func close() async {
        await executor.close()
    }

    /// Makes one attempt to replace the connection.
    ///
    /// The attempt ends open requests. If it fails, the runtime stays
    /// ``RuntimeState/reconnecting`` and you can call this again, so check
    /// ``state()`` afterwards. In any state other than running or
    /// reconnecting this does nothing.
    ///
    /// ``start(reconnect:)`` and ``withRunning(reconnect:_:)`` call this for you
    /// after a loss. After ``start()`` or ``run()`` nothing reconnects by itself
    /// over MQTT.
    public func reconnect() async {
        await executor.reconnect()
    }

    /// Returns the current lifecycle state.
    ///
    /// It does not tell a runtime that was never started from a stopped one.
    @available(*, deprecated, message: "Use state(), which also reports a runtime that was never started.")
    public func lifecycleState() async -> RuntimeLifecycleState {
        await executor.lifecycleState()
    }

    /// Returns the current lifecycle state.
    public func state() async -> RuntimeState {
        await executor.runtimeState()
    }

    /// Returns the current lifecycle state, and each later change.
    ///
    /// The stream starts with the present state. A slow reader gets only the
    /// newest one, so a short outage can pass unseen. The stream ends after the
    /// first ``RuntimeState/stopped``, ``RuntimeState/failed`` or
    /// ``RuntimeState/closed``.
    /// - Returns: A stream of its own for each call.
    public func states() async -> AsyncStream<RuntimeState> {
        await executor.states()
    }

    /// Submits one owned inbound frame to the bounded ingress queue.
    package func receive(_ frame: RuntimeInboundFrame) async -> RuntimeReceipt {
        await executor.receive(frame)
    }

    /// Submits one owned local operation to `ProtocolProcessor`.
    public func publish(_ operation: RuntimeOperation, nowMS: UInt32? = nil) async -> RuntimeReceipt {
        await executor.publish(operation, nowMS: nowMS ?? monotonicNowMS())
    }

    /// Publishes a closed one-way operation through the shared processor.
    public func publish(_ operation: RuntimeOneWayOperation, nowMS: UInt32? = nil) async -> RuntimeReceipt {
        await publish(RuntimeOperation(oneWay: operation, sourceID: executor.definition.sourceID), nowMS: nowMS)
    }

    /// Publishes a one-way operation, and waits for room when the queue is full.
    ///
    /// `publish(_:nowMS:)` refuses the operation at once in that case. The
    /// publications that wait keep their order. Another publication that does not
    /// wait can go before them. While the runtime is reconnecting, the operation
    /// waits for room in the queue for that time.
    ///
    /// An accepted operation is not sent or delivered yet.
    ///
    /// - Parameters:
    ///   - operation: The one-way operation.
    ///   - limit: The longest time to wait. Zero does not wait.
    /// - Returns: The admission receipt. It is `.rejected(.capacityExceeded)`
    ///   when there was no room in time, when the task was cancelled, or when
    ///   ``RuntimeCapacities/dispatch`` publications wait already. When the
    ///   runtime stops, it is `.rejected(.notRunning(_:))`.
    public func publish(_ operation: RuntimeOneWayOperation, waitingAtMost limit: Duration) async -> RuntimeReceipt {
        let deadline = ContinuousClock.now.advanced(by: limit)
        return await executor.publish(
            RuntimeOperation(oneWay: operation, sourceID: executor.definition.sourceID), waitingUntil: deadline
        )
    }

    /// Starts a request that can receive multiple matching responses.
    ///
    /// A noncanonical Update reserves two wire correlations. Use the supplied
    /// ID to select both sets of responses and cancel the request.
    ///
    /// When no request slot is free, requests past their deadline expire, and
    /// then the oldest answered Calls and Updates give up their slots.
    /// - Parameters:
    ///   - request: The local request and its response timeout.
    ///   - nowMS: Monotonic start time, defaulting to the runtime clock.
    /// - Returns: The admission result for the entire request.
    public func request(_ request: RuntimeRequest, nowMS: UInt32? = nil) async -> RuntimeReceipt {
        await publish(RuntimeOperation(request: request, sourceID: executor.definition.sourceID), nowMS: nowMS)
    }

    /// Publishes a responder response through the shared processor.
    public func respond(_ response: RuntimeResponse, nowMS: UInt32? = nil) async -> RuntimeReceipt {
        await publish(RuntimeOperation(response: response, sourceID: executor.definition.sourceID), nowMS: nowMS)
    }

    /// Expires request correlations using caller-supplied monotonic time.
    @discardableResult
    public func expire(nowMS: UInt32) async -> Bool {
        await executor.expire(nowMS: nowMS)
    }

    /// Ends local response tracking without withdrawing published messages.
    /// - Parameter correlationID: Either wire ID of an active request.
    /// - Returns: Whether the request was active. Both IDs of a dual Update
    ///   are cancelled together.
    @discardableResult
    public func cancel(correlationID: UUID16) async -> Bool {
        await executor.cancel(correlationID: correlationID)
    }

    /// Returns the bounded runtime event stream. Readers compete for one queue.
    /// Hosted runtimes discard events when no reader holds the stream. Obtain
    /// the stream before startup to observe initial events.
    /// Cancelling a waiting reader finishes this stream for all readers, including
    /// subsequent calls. Builder event registrations have independent queues.
    public func events() async -> AsyncStream<RuntimeEvent> {
        await executor.events()
    }

    /// Returns the bounded supervision diagnostic stream.
    public func diagnostics() async -> AsyncStream<RuntimeDiagnostic> {
        await executor.diagnostics()
    }

    /// Publishes one local object with a soft-state presence lease.
    ///
    /// The runtime refreshes the accepted bytes until you publish a Deadvertise
    /// for the object or stop the runtime. Repeating the same declaration is
    /// idempotent. Withdraw the object before declaring different bytes or a
    /// different lease for that identity.
    ///
    /// - Parameters:
    ///   - objectID: The local object identity to advertise.
    ///   - object: The complete CBOR object, with an `objectId` matching `objectID`.
    ///   - leaseMS: Declared lease in milliseconds, `1000...3_600_000`.
    /// - Returns: The admission receipt. Presence must be enabled and the
    ///   runtime must be running on an `axoloty/1` transport.
    public func advertise(
        objectID: UUID16,
        object: [UInt8],
        leaseMS: UInt32
    ) async -> RuntimeReceipt {
        await executor.advertisePresence(objectID: objectID, object: object, leaseMS: leaseMS)
    }

    /// Replaces the advertised bytes of one local object.
    ///
    /// Peers accept new bytes only after a Deadvertise. The runtime queues the
    /// Deadvertise and the new Advertise together, or refuses both, so a full
    /// queue never leaves the object withdrawn. An object that this runtime does
    /// not hold is only advertised. Handlers and event streams of this runtime
    /// get both events.
    ///
    /// With a lease, the runtime refreshes the new bytes as in
    /// ``advertise(objectID:object:leaseMS:)``, and repeating the same
    /// declaration sends nothing. Without one, it sends the object each time.
    /// Use this for application objects. The runtime refuses its own identity
    /// and its IO endpoints.
    ///
    /// Until both messages are sent, a runtime with
    /// ``RuntimeCapacities/hosted`` needs room for the old and the new bytes.
    ///
    /// - Parameters:
    ///   - objectID: The local object identity.
    ///   - object: The complete object in the encoding of the transport, with an
    ///     `objectId` that matches `objectID`.
    ///   - leaseMS: The lease in milliseconds, `1000...3_600_000`, or `nil` for an
    ///     object without a lease. A lease needs enabled presence.
    ///   - limit: The longest time to wait for room. Zero does not wait.
    /// - Returns: The admission receipt. If it is a rejection, the previous
    ///   object is still advertised. It is `.rejected(.capacityExceeded)` when
    ///   there was no room in time or when the task was cancelled, and
    ///   `.rejected(.notRunning(_:))` unless the runtime is running. One
    ///   rejection is different: if the withdrawal fails the runtime through a
    ///   full event stream, the receipt is `.rejected(.notRunning(.failed))`
    ///   and the withdrawal can still go out.
    public func replace(
        objectID: UUID16,
        object: [UInt8],
        leaseMS: UInt32? = nil,
        waitingAtMost limit: Duration = .zero
    ) async -> RuntimeReceipt {
        await executor.replace(
            objectID: objectID, object: object, leaseMS: leaseMS, waitingUntil: .now.advanced(by: limit)
        )
    }

    /// Reads the runtime's current peer records without renewing or expiring leases.
    ///
    /// A missing record does not establish that its owner left. A local object
    /// can replace a peer record, and a later Advertise can restore it. Check for
    /// newer application evidence before acting on a snapshot.
    ///
    /// - Returns: At most `protocolMaximumObjects` records, or `nil` unless running.
    ///   An empty snapshot means the running runtime tracks no peer objects.
    @_spi(AxolotyExperimental)
    public func peerTrackingSnapshot() async -> RuntimePeerTrackingSnapshot? {
        await executor.peerTrackingSnapshot()
    }

    /// Returns the bounded stream of peer objects whose lease ended without a
    /// refresh, with or without a slot in the object table.
    ///
    /// The stream finishes at shutdown and is empty and finished when presence
    /// is disabled. When its buffer fills, it retains the older reports.
    /// - Returns: The runtime's presence expiry stream.
    public func presenceExpiries() async -> AsyncStream<RuntimePresenceExpiry> {
        await executor.presenceExpiries()
    }

    /// Returns the number of open links to other hosts, and each later change.
    ///
    /// A link is an open connection of the transport. With experimental Zenoh, a
    /// running host in peer or router mode can have none: nobody is there, or the
    /// host is still connecting. A message that it publishes meanwhile reaches
    /// nobody. When a link appears, the runtime announces its objects and sends
    /// its open Discover requests again.
    ///
    /// The stream starts with the present number. A slow reader gets only the
    /// newest one. The stream finishes when the runtime stops. It is empty if the
    /// transport does not report links, such as MQTT.
    /// - Returns: A stream of its own for each call.
    public func linkCounts() async -> AsyncStream<Int> {
        await executor.linkCounts()
    }

    /// Returns coalesced supervision counters without exposing transport state.
    public func diagnosticsSnapshot() async -> RuntimeDiagnostics {
        await executor.diagnosticsSnapshot()
    }

    /// Returns an owned conformance observation from the production executor.
    ///
    /// This SPI is restricted to first-party profile conformance tests. It
    /// exposes copied actions and bounded state, never borrowed wire values or
    /// a mutation handle.
    package func conformanceObservation() async -> RuntimeConformanceObservation {
        await executor.conformanceObservation()
    }

    func typedIoFlushAttemptsForTesting() async -> Int {
        await executor.typedIoFlushAttemptsForTesting()
    }
}

/// A copied protocol state used by first-party profile conformance tests.
package struct RuntimeConformanceState: Sendable, Equatable {
    /// Active advertised object identities.
    public let activeObjectIDs: [UUID16]
    /// Outstanding request correlations.
    public let pendingCorrelationIDs: [UUID16]
    /// Active association source identities.
    public let associationSourceIDs: [UUID16]
    /// Current protocol generation.
    public let generation: UInt32

    /// Creates a copied state projection.
    public init(
        activeObjectIDs: [UUID16],
        pendingCorrelationIDs: [UUID16],
        associationSourceIDs: [UUID16],
        generation: UInt32
    ) {
        self.activeObjectIDs = activeObjectIDs
        self.pendingCorrelationIDs = pendingCorrelationIDs
        self.associationSourceIDs = associationSourceIDs
        self.generation = generation
    }
}

/// Owned actions and state captured from one production runtime operation.
package struct RuntimeConformanceObservation: Sendable, Equatable {
    /// Actions emitted by the operation in order.
    public let actions: [OwnedProtocolAction]
    /// State after the operation.
    public let state: RuntimeConformanceState

    /// Creates a conformance observation.
    public init(actions: [OwnedProtocolAction], state: RuntimeConformanceState) {
        self.actions = actions
        self.state = state
    }
}
