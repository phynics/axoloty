// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire

/// Fixed configuration consumed once by a separated-capacity static runtime.
///
/// Use this definition with ``StaticFramedRuntime`` when a device needs
/// larger encoded protocol frames (for example, 8,056-byte frames) while
/// keeping local typed IO endpoint snapshots and pending values bounded to a
/// smaller byte limit (for example, 512 bytes).
public struct StaticFramedRuntimeDefinition<let frameCapacity: Int, let ioValueCapacity: Int>: ~Copyable {
    /// Maximum frame limit accepted by ``StaticFramedRuntimeDefinition`` and ``StaticFramedRuntime``.
    ///
    /// Matches the 8 MiB public frame ceiling while leaving 32-bit device targets
    /// free of integer overflow.
    public static var maximumSupportedFrameBytes: Int { 8 * 1024 * 1024 }

    /// Source for IO advertisements and registry identity for handle validation.
    public let registryID: ObjectID
    /// Families enabled for this firmware image.
    public let capabilities: ProtocolCapabilities
    /// Optional maximum number of simultaneously advertised objects.
    ///
    /// When `nil`, the consuming runtime's storage capacity is used.
    public let maximumObjects: Int?
    /// Optional maximum number of outstanding request correlations.
    ///
    /// When `nil`, the consuming runtime's storage capacity is used.
    public let maximumPendingCorrelations: Int?
    /// The wire profile the consuming runtime reads and writes.
    ///
    /// The binding chooses one profile at composition time. The shared
    /// ``WireCodec`` handles encoding and decoding. Static IO registration
    /// requires the default `coaty/3` profile.
    public let wireCodec: WireCodec
    /// Opt-in soft-state presence policy.
    ///
    /// Presence requires `axoloty/1`; the default keeps legacy behavior.
    public let presencePolicy: ProtocolPresencePolicy

    /// Frame payload storage ceiling. An explicit codec limit can lower admission.
    public var maximumPayloadBytes: Int { frameCapacity }
    /// Frame payload storage ceiling for this definition specialization.
    public static var maximumPayloadBytes: Int { frameCapacity }
    /// Frame payload storage ceiling. An explicit codec limit can lower admission.
    public var maximumFrameBytes: Int { frameCapacity }
    /// Frame payload storage ceiling for this definition specialization.
    public static var maximumFrameBytes: Int { frameCapacity }
    /// Local typed IO endpoint object and pending-value storage ceiling.
    public var maximumIoValueBytes: Int { ioValueCapacity }
    /// Local typed IO endpoint object and pending-value storage ceiling for this specialization.
    public static var maximumIoValueBytes: Int { ioValueCapacity }

    /// Creates a bounded separated-capacity static definition.
    ///
    /// - Parameters:
    ///   - registryID: Source for IO advertisements and registry identity for handle validation.
    ///   - capabilities: Families accepted by this binding.
    ///   - maximumObjects: Optional maximum number of simultaneously advertised objects.
    ///   - maximumPendingCorrelations: Optional maximum number of outstanding request correlations.
    ///   - wireCodec: The wire profile this binding reads and writes. The
    ///     default is the sealed `coaty/3` JSON profile.
    /// - Throws: ``ProtocolCapacityError`` if `frameCapacity` or `ioValueCapacity`
    ///   is negative, `frameCapacity` exceeds ``maximumSupportedFrameBytes``, or
    ///   `ioValueCapacity` exceeds `min(frameCapacity, WireBufferConfig.maxPayloadSize)`.
    public init(
        registryID: ObjectID,
        capabilities: ProtocolCapabilities = .coatyCore3,
        maximumObjects: Int? = nil,
        maximumPendingCorrelations: Int? = nil,
        wireCodec: WireCodec = WireCodec(profile: .coaty3JSON)
    ) throws(ProtocolCapacityError) {
        try validateFramedCapacities(frameCapacity: frameCapacity, ioValueCapacity: ioValueCapacity)
        self.registryID = registryID
        self.capabilities = capabilities
        self.maximumObjects = maximumObjects
        self.maximumPendingCorrelations = maximumPendingCorrelations
        self.wireCodec = wireCodec
        self.presencePolicy = .disabled
    }

    /// Creates a bounded separated-capacity static definition with an explicit presence policy.
    ///
    /// Presence requires `axoloty/1`; an invalid combination throws before the
    /// definition exists.
    ///
    /// - Parameters:
    ///   - registryID: Source for IO advertisements and registry identity for handle validation.
    ///   - capabilities: Families accepted by this binding.
    ///   - maximumObjects: Optional maximum number of simultaneously advertised objects.
    ///   - maximumPendingCorrelations: Optional maximum number of outstanding request correlations.
    ///   - wireCodec: The wire profile this binding reads and writes.
    ///   - presencePolicy: Opt-in soft-state presence.
    /// - Throws: ``StaticRuntimeDefinitionError`` when a capacity is outside
    ///   its supported bound or presence is requested for a non-`axoloty/1` profile.
    public init(
        registryID: ObjectID,
        capabilities: ProtocolCapabilities = .coatyCore3,
        maximumObjects: Int? = nil,
        maximumPendingCorrelations: Int? = nil,
        wireCodec: WireCodec = WireCodec(profile: .coaty3JSON),
        presencePolicy: ProtocolPresencePolicy
    ) throws(StaticRuntimeDefinitionError) {
        do throws(ProtocolCapacityError) {
            try validateFramedCapacities(frameCapacity: frameCapacity, ioValueCapacity: ioValueCapacity)
        } catch {
            throw .capacity(error)
        }
        if presencePolicy == .enabled, wireCodec.profile != .axoloty1CBOR {
            throw .presence(.unsupportedWireProfile)
        }
        self.registryID = registryID
        self.capabilities = capabilities
        self.maximumObjects = maximumObjects
        self.maximumPendingCorrelations = maximumPendingCorrelations
        self.wireCodec = wireCodec
        self.presencePolicy = presencePolicy
    }
}

/// A synchronous, fixed-storage runtime with independent frame and local IO value capacities.
///
/// ``StaticFramedRuntime`` preserves the exact single-processor, owning action sink,
/// subscription registry, and typed IO composition of ``StaticRuntime``, while
/// separating `frameCapacity` (retained action payload arena and protocol frame
/// admission) from `ioValueCapacity` (local endpoint object snapshots and pending
/// latest IO slots). Firmware configuring larger frames with small local IO values
/// pays once for the action arena instead of sizing every endpoint slot to the
/// frame limit.
public struct StaticFramedRuntime<
    let capacity: Int,
    let frameCapacity: Int,
    let ioValueCapacity: Int
>: ~Copyable {
    var core: StaticRuntimeCore<capacity, frameCapacity, ioValueCapacity>

    /// Creates a separated-capacity runtime with a sealed capability profile and fixed limits.
    ///
    /// This initializer always disables presence; use a
    /// ``StaticFramedRuntimeDefinition`` with an enabled presence policy to opt in.
    ///
    /// - Parameters:
    ///   - registryID: Source for IO advertisements and registry identity for handle validation.
    ///   - capabilities: Families accepted by this binding.
    ///   - maximumObjects: Maximum simultaneous advertised objects.
    ///   - maximumPendingCorrelations: Maximum outstanding request correlations.
    ///   - wireCodec: The wire profile this binding reads and writes. The
    ///     default is the sealed `coaty/3` JSON profile.
    /// - Throws: ``ProtocolCapacityError`` if any limit is negative or exceeds its
    ///   supported storage bound.
    public init(
        registryID: ObjectID,
        capabilities: ProtocolCapabilities = .coatyCore3,
        maximumObjects: Int = capacity,
        maximumPendingCorrelations: Int = capacity,
        wireCodec: WireCodec = WireCodec(profile: .coaty3JSON)
    ) throws(ProtocolCapacityError) {
        try validateFramedCapacities(frameCapacity: frameCapacity, ioValueCapacity: ioValueCapacity)
        guard maximumObjects >= 0 else {
            throw ProtocolCapacityError(.negativeCapacity, parameter: "maximumObjects")
        }
        guard maximumObjects <= capacity else {
            throw ProtocolCapacityError(.exceedsMaximum, parameter: "maximumObjects")
        }
        guard maximumPendingCorrelations >= 0 else {
            throw ProtocolCapacityError(.negativeCapacity, parameter: "maximumPendingCorrelations")
        }
        guard maximumPendingCorrelations <= capacity else {
            throw ProtocolCapacityError(.exceedsMaximum, parameter: "maximumPendingCorrelations")
        }
        self.core = StaticRuntimeCore(
            registryID: registryID,
            capabilities: capabilities,
            maximumObjects: maximumObjects,
            maximumPendingCorrelations: maximumPendingCorrelations,
            wireCodec: wireCodec,
            routeClassifier: ExactProtocolRouteClassifier(
                externalRoute: "external/wire-compat-v1/io-external-1"
            ),
            presencePolicy: .disabled
        )
    }

    /// Consumes fixed configuration and binds one exact route classifier.
    ///
    /// - Parameters:
    ///   - definition: Validated configuration consumed during initialization.
    ///   - routeClassifier: Binding-owned route classifier for external IO admission.
    public init(
        definition: consuming StaticFramedRuntimeDefinition<frameCapacity, ioValueCapacity>,
        routeClassifier: ExactProtocolRouteClassifier
    ) {
        let maximumObjects = definition.maximumObjects ?? capacity
        let maximumPendingCorrelations = definition.maximumPendingCorrelations ?? capacity
        precondition(maximumObjects >= 0 && maximumObjects <= capacity)
        precondition(maximumPendingCorrelations >= 0 && maximumPendingCorrelations <= capacity)
        self.core = StaticRuntimeCore(
            registryID: definition.registryID,
            capabilities: definition.capabilities,
            maximumObjects: maximumObjects,
            maximumPendingCorrelations: maximumPendingCorrelations,
            wireCodec: definition.wireCodec,
            routeClassifier: routeClassifier,
            presencePolicy: definition.presencePolicy
        )
    }

    /// The processor's fixed-storage state observation.
    public var state: ProtocolStateSnapshot { core.state }

    /// Copies the identity-bearing processor state into caller-owned storage.
    ///
    /// This projection is intended for bounded diagnostics and conformance
    /// traces. It does not expose the processor or retain any borrowed value.
    ///
    /// - Parameter projection: Caller-owned fixed-size state snapshot.
    public func copyState(into projection: inout ProtocolFixedStateSnapshot<capacity>) {
        core.copyState(into: &projection)
    }

    /// Frame payload storage ceiling. An explicit codec limit can lower admission.
    public var maximumPayloadBytes: Int { frameCapacity }
    /// Maximum frame payload accepted by this runtime specialization.
    public static var maximumPayloadBytes: Int { frameCapacity }
    /// Frame payload storage ceiling. An explicit codec limit can lower admission.
    public var maximumFrameBytes: Int { frameCapacity }
    /// Maximum frame payload accepted by this runtime specialization.
    public static var maximumFrameBytes: Int { frameCapacity }
    /// Local typed IO endpoint object and pending-value storage ceiling.
    public var maximumIoValueBytes: Int { ioValueCapacity }
    /// Local typed IO endpoint object and pending-value storage ceiling for this specialization.
    public static var maximumIoValueBytes: Int { ioValueCapacity }

    /// Registers a synchronous numeric-context handler.
    ///
    /// - Parameters:
    ///   - selector: Protocol event selector to match during drain.
    ///   - key: Optional channel or advertise filter bytes.
    ///   - handler: Noncapturing handler entry and numeric context.
    /// - Returns: A generation-protected subscription token.
    /// - Throws: ``ProtocolError`` when subscription storage is exhausted or the selector is invalid.
    public mutating func register(
        selector: ProtocolSubscriptionSelector,
        key: ByteSlice? = nil,
        handler: ProtocolHandlerEntry
    ) throws(ProtocolError) -> ProtocolSubscriptionToken {
        try core.register(selector: selector, key: key, handler: handler)
    }

    /// Removes a previously registered handler.
    ///
    /// - Parameter token: Token previously returned by ``register(selector:key:handler:)``.
    /// - Returns: Whether a live slot matched the token.
    public mutating func unregister(_ token: ProtocolSubscriptionToken) -> ProtocolUnregisterOutcome {
        core.unregister(token)
    }

    /// Processes one local operation and retains its action until ``drain(_:)``.
    ///
    /// - Parameters:
    ///   - operation: Closed local operation with borrowed payload data.
    ///   - nowMS: Caller-supplied monotonic time in milliseconds.
    /// - Returns: The atomic processor admission outcome.
    public mutating func send(
        _ operation: ProtocolLocalOperation,
        nowMS: UInt32 = 0
    ) -> ProtocolProcessOutcome {
        core.send(operation, nowMS: nowMS)
    }

    /// Processes one local operation with a binding-owned route classifier.
    ///
    /// - Parameters:
    ///   - operation: Closed local operation with borrowed payload data.
    ///   - nowMS: Caller-supplied monotonic time in milliseconds.
    ///   - classifier: Binding-owned route classifier.
    /// - Returns: The atomic processor admission outcome.
    public mutating func send<Classifier: ProtocolRouteClassifier>(
        _ operation: ProtocolLocalOperation,
        nowMS: UInt32 = 0,
        classifier: Classifier
    ) -> ProtocolProcessOutcome {
        core.send(operation, nowMS: nowMS, classifier: classifier)
    }

    /// Processes one inbound frame and retains its action until ``drain(_:)``.
    ///
    /// - Parameters:
    ///   - frame: Borrowed protocol frame for the duration of this call.
    ///   - nowMS: Caller-supplied monotonic time in milliseconds.
    /// - Returns: The atomic processor admission outcome.
    public mutating func receive(
        _ frame: BorrowedProtocolFrame,
        nowMS: UInt32
    ) -> ProtocolProcessOutcome {
        core.receive(frame, nowMS: nowMS)
    }

    /// Parses one caller-owned topic and payload synchronously, then routes
    /// the borrowed frame through the shared processor. The input buffers are
    /// borrowed only for the duration of this call.
    ///
    /// - Parameters:
    ///   - topic: Borrowed profile topic bytes.
    ///   - payload: Borrowed encoded protocol payload bytes.
    ///   - nowMS: Caller-supplied monotonic time in milliseconds.
    /// - Returns: The atomic processor admission outcome.
    public mutating func receive(
        topic: ByteSlice,
        payload: ByteSlice,
        nowMS: UInt32
    ) -> ProtocolProcessOutcome {
        core.receive(topic: topic, payload: payload, nowMS: nowMS)
    }

    /// Processes one inbound frame with a binding-owned route classifier.
    ///
    /// - Parameters:
    ///   - frame: Borrowed protocol frame for the duration of this call.
    ///   - nowMS: Caller-supplied monotonic time in milliseconds.
    ///   - classifier: Binding-owned route classifier.
    /// - Returns: The atomic processor admission outcome.
    public mutating func receive<Classifier: ProtocolRouteClassifier>(
        _ frame: BorrowedProtocolFrame,
        nowMS: UInt32,
        classifier: Classifier
    ) -> ProtocolProcessOutcome {
        core.receive(frame, nowMS: nowMS, classifier: classifier)
    }

    /// Receives an external IO value using the runtime's exact route classifier.
    ///
    /// - Parameters:
    ///   - externalRoute: Exact route borrowed for this call.
    ///   - payload: Application bytes borrowed for this call.
    ///   - nowMS: Monotonic receive time in milliseconds.
    ///   - maximumTopicLength: Binding's route byte budget, capped by protocol storage.
    /// - Returns: The processor outcome, or a capacity rejection for an undrained batch.
    public mutating func receive(
        externalRoute: ByteSlice,
        payload: ByteSlice,
        nowMS: UInt32,
        maximumTopicLength: Int = WireBufferConfig.maxTopicLength
    ) -> ProtocolProcessOutcome {
        core.receive(
            externalRoute: externalRoute,
            payload: payload,
            nowMS: nowMS,
            maximumTopicLength: maximumTopicLength
        )
    }

    /// Receives an external IO value using the binding's association classifier.
    ///
    /// - Parameters:
    ///   - externalRoute: Exact route borrowed for this call.
    ///   - payload: Application bytes borrowed for this call.
    ///   - nowMS: Monotonic receive time in milliseconds.
    ///   - classifier: The route policy used to admit the corresponding Associate.
    ///   - maximumTopicLength: Binding's route byte budget, capped by protocol storage.
    /// - Returns: The processor outcome, or a capacity rejection for an undrained batch.
    public mutating func receive<Classifier: ProtocolRouteClassifier>(
        externalRoute: ByteSlice,
        payload: ByteSlice,
        nowMS: UInt32,
        classifier: Classifier,
        maximumTopicLength: Int = WireBufferConfig.maxTopicLength
    ) -> ProtocolProcessOutcome {
        core.receive(
            externalRoute: externalRoute,
            payload: payload,
            nowMS: nowMS,
            classifier: classifier,
            maximumTopicLength: maximumTopicLength
        )
    }

    /// Expires all requests whose caller-supplied deadlines have elapsed.
    ///
    /// - Parameter nowMS: Caller-supplied monotonic time in milliseconds.
    /// - Returns: Whether at least one request expired.
    public mutating func expire(nowMS: UInt32) -> Bool {
        core.expire(nowMS: nowMS)
    }

    /// Cancels one local request without emitting a wire operation.
    ///
    /// - Parameter correlationID: Correlation identity of the outstanding request.
    /// - Returns: Whether an active request matched and was cancelled.
    public mutating func cancel(correlationID: UUID16) -> Bool {
        core.cancel(correlationID: correlationID)
    }

    /// Removes the first expired leased peer object.
    ///
    /// The caller loops until this returns `nil`; each call removes one object
    /// and keeps its Associate rows. It returns `nil` when presence is
    /// disabled or suspended.
    ///
    /// - Parameter nowMS: Caller-supplied monotonic time in milliseconds.
    /// - Returns: The removed source and object identities, or `nil`.
    public mutating func expirePresence(nowMS: UInt32) -> (sourceID: UUID16, objectID: UUID16)? {
        core.expirePresence(nowMS: nowMS)
    }

    /// Suspends presence for an interrupted static transport.
    ///
    /// Leased peers survive; unleased peer entries are discarded like a hard
    /// reset. The retained action batch and transport-local IO state are
    /// released; drain before calling if the batch must be delivered. A
    /// presence-disabled runtime treats this as a no-op.
    public mutating func suspendPresence() {
        core.suspendPresence()
    }

    /// Re-bases retained peers after the static transport is usable again.
    ///
    /// Repeated calls on the resolved edge are idempotent, and a resume without
    /// a preceding suspend is a no-op. Peer expiry stays suppressed until this
    /// call. A presence-disabled runtime treats this as a no-op.
    ///
    /// - Parameter nowMS: Caller-supplied monotonic time in milliseconds.
    public mutating func resumePresence(nowMS: UInt32) {
        core.resumePresence(nowMS: nowMS)
    }

    /// Clears transport-local state so a reconnect can replay local state.
    public mutating func resetTransport() {
        core.resetTransport()
    }

    /// Copies one active actor route into caller-owned transport storage.
    ///
    /// - Parameters:
    ///   - actorId: Target actor UUID.
    ///   - output: Caller-owned buffer receiving the UTF-8 route bytes.
    ///   - outputCapacity: Byte capacity of `output`.
    /// - Returns: Number of bytes written, or `nil` when absent or oversized.
    public func copyActorRoute(
        actorId: UUID16,
        to output: UnsafeMutablePointer<UInt8>,
        capacity outputCapacity: Int
    ) -> Int? {
        core.copyActorRoute(actorId: actorId, to: output, capacity: outputCapacity)
    }

    /// Number of actions waiting for synchronous delivery.
    public var actionCount: Int { core.actionCount }

    /// Delivers and removes all retained actions through call-scoped borrows.
    ///
    /// Registered handlers are invoked synchronously in slot order. The body
    /// is never retained by the runtime.
    ///
    /// - Parameter body: Synchronous visitor invoked for each retained action.
    /// - Returns: Number of actions drained.
    @discardableResult
    public mutating func drain(_ body: (BorrowedProtocolAction) -> Void) -> Int {
        core.drain(body)
    }

    // MARK: - Typed IO

    /// Publishes one typed IO value through active associations.
    ///
    /// - Parameters:
    ///   - value: Borrowed application value encoded during this call.
    ///   - source: Registered source handle.
    ///   - nowMS: Wrapping monotonic time in milliseconds.
    /// - Returns: The bounded publication admission result.
    public mutating func publishIoValue<Value: IoEndpointValue>(
        _ value: borrowing Value,
        from source: IoSource<Value>,
        nowMS: UInt32
    ) -> IoPublicationReceipt {
        core.publishIoValue(value, from: source, nowMS: nowMS)
    }

    /// Returns the processor-owned source association projection.
    ///
    /// - Parameter source: Registered source handle.
    /// - Returns: Current complete association state.
    /// - Throws: ``ProtocolError`` when the handle is stale or foreign.
    public borrowing func ioAssociationState<Value: IoEndpointValue>(
        of source: IoSource<Value>
    ) throws(ProtocolError) -> IoAssociationState {
        try core.ioAssociationState(of: source)
    }

    /// Returns the processor-owned actor association projection.
    ///
    /// - Parameter actor: Registered actor handle.
    /// - Returns: Current complete association state.
    /// - Throws: ``ProtocolError`` when the handle is stale or foreign.
    public borrowing func ioAssociationState<Value: IoEndpointValue>(
        of actor: IoActor<Value>
    ) throws(ProtocolError) -> IoAssociationState {
        try core.ioAssociationState(of: actor)
    }

    /// Visits the current source projection when its generation changed.
    ///
    /// - Parameters:
    ///   - source: Registered source handle.
    ///   - generation: Last generation observed by the caller.
    ///   - body: Synchronous visitor for the complete current snapshot.
    /// - Returns: `true` when `body` received a newer snapshot.
    /// - Throws: ``ProtocolError`` when the handle is stale or foreign.
    public borrowing func visitIoAssociationState<Value: IoEndpointValue>(
        of source: IoSource<Value>,
        after generation: UInt32,
        _ body: (borrowing IoAssociationState) -> Void
    ) throws(ProtocolError) -> Bool {
        try core.visitIoAssociationState(of: source, after: generation, body)
    }

    /// Visits the current actor projection when its generation changed.
    ///
    /// - Parameters:
    ///   - actor: Registered actor handle.
    ///   - generation: Last generation observed by the caller.
    ///   - body: Synchronous visitor for the complete current snapshot.
    /// - Returns: `true` when `body` received a newer snapshot.
    /// - Throws: ``ProtocolError`` when the handle is stale or foreign.
    public borrowing func visitIoAssociationState<Value: IoEndpointValue>(
        of actor: IoActor<Value>,
        after generation: UInt32,
        _ body: (borrowing IoAssociationState) -> Void
    ) throws(ProtocolError) -> Bool {
        try core.visitIoAssociationState(of: actor, after: generation, body)
    }

    /// Flushes pending latest values in stable source-slot order.
    ///
    /// - Parameter nowMS: Wrapping monotonic time in milliseconds.
    /// - Returns: The number of source values accepted for publication.
    @discardableResult
    public mutating func flushIo(nowMS: UInt32) -> Int {
        core.flushIo(nowMS: nowMS)
    }

    /// Registers a typed, fixed-representation IO source.
    ///
    /// - Parameters:
    ///   - metadata: Source metadata consumed by registration.
    ///   - valueType: Concrete value type used for publication.
    ///   - publication: Local publication timing policy.
    /// - Returns: A provenance-bound source handle.
    /// - Throws: ``ProtocolError`` with `.unsupportedCapability` on `axoloty/1`,
    ///   or another protocol error if registration cannot commit atomically.
    public mutating func registerIoSource<Value: IoValue>(
        metadata: consuming Object<IoSourceMetadata>,
        as valueType: Value.Type,
        publication: IoPublicationPolicy = .immediate
    ) throws(ProtocolError) -> IoSource<Value> {
        try core.registerIoSource(metadata: metadata, as: valueType, publication: publication)
    }

    /// Registers a source whose dynamic representation is fixed by the caller.
    ///
    /// - Parameters:
    ///   - metadata: Source metadata consumed by registration.
    ///   - representation: Representation accepted by this endpoint.
    ///   - publication: Local publication timing policy.
    /// - Returns: A provenance-bound dynamic source handle.
    /// - Throws: ``ProtocolError`` with `.unsupportedCapability` on `axoloty/1`,
    ///   or another protocol error if registration cannot commit atomically.
    public mutating func registerDynamicIoSource(
        metadata: consuming Object<IoSourceMetadata>,
        representation: IoValueRepresentation,
        publication: IoPublicationPolicy = .immediate
    ) throws(ProtocolError) -> IoSource<DynamicIoValue> {
        try core.registerDynamicIoSource(
            metadata: metadata,
            representation: representation,
            publication: publication
        )
    }

    /// Registers a macro-generated synchronous IO actor.
    ///
    /// - Parameters:
    ///   - metadata: Actor metadata consumed by registration.
    ///   - handler: Generated handler entry and numeric context.
    ///   - recommendedUpdateRateMS: Optional association recommendation.
    /// - Returns: A provenance-bound actor handle.
    /// - Throws: ``ProtocolError`` with `.unsupportedCapability` on `axoloty/1`,
    ///   or another protocol error if registration cannot commit atomically.
    public mutating func registerIoActor<Handler: StaticIoActorHandler>(
        metadata: consuming Object<IoActorMetadata>,
        handler: StaticIoHandler<Handler>,
        recommendedUpdateRateMS: UInt32? = nil
    ) throws(ProtocolError) -> IoActor<Handler.Value> {
        try core.registerIoActor(
            metadata: metadata,
            handler: handler,
            recommendedUpdateRateMS: recommendedUpdateRateMS
        )
    }

    /// Registers a dynamic actor with a fixed accepted representation.
    ///
    /// - Parameters:
    ///   - metadata: Actor metadata consumed by registration.
    ///   - representation: Representation accepted by this endpoint.
    ///   - handler: Generated dynamic handler entry and numeric context.
    ///   - recommendedUpdateRateMS: Optional association recommendation.
    /// - Returns: A provenance-bound dynamic actor handle.
    /// - Throws: ``ProtocolError`` with `.unsupportedCapability` on `axoloty/1`,
    ///   or another protocol error if registration cannot commit atomically.
    public mutating func registerDynamicIoActor<Handler: StaticIoActorHandler>(
        metadata: consuming Object<IoActorMetadata>,
        representation: IoValueRepresentation,
        handler: StaticIoHandler<Handler>,
        recommendedUpdateRateMS: UInt32? = nil
    ) throws(ProtocolError) -> IoActor<DynamicIoValue> where Handler.Value == DynamicIoValue {
        try core.registerDynamicIoActor(
            metadata: metadata,
            representation: representation,
            handler: handler,
            recommendedUpdateRateMS: recommendedUpdateRateMS
        )
    }

    /// Replays a retained source Advertise operation through the ordinary path.
    ///
    /// - Parameter source: Previously registered source handle.
    /// - Throws: ``ProtocolError`` when the handle or replay is invalid.
    public mutating func replayIoAdvertisement<Value: IoEndpointValue>(
        for source: IoSource<Value>
    ) throws(ProtocolError) {
        try core.replayIoAdvertisement(for: source)
    }

    /// Replays a retained actor Advertise operation through the ordinary path.
    ///
    /// - Parameter actor: Previously registered actor handle.
    /// - Throws: ``ProtocolError`` when the handle or replay is invalid.
    public mutating func replayIoAdvertisement<Value: IoEndpointValue>(
        for actor: IoActor<Value>
    ) throws(ProtocolError) {
        try core.replayIoAdvertisement(for: actor)
    }
}

private func validateFramedCapacities(
    frameCapacity: Int,
    ioValueCapacity: Int
) throws(ProtocolCapacityError) {
    guard frameCapacity >= 0 else {
        throw ProtocolCapacityError(.negativeCapacity, parameter: "frameCapacity")
    }
    guard frameCapacity <= StaticFramedRuntimeDefinition<0, 0>.maximumSupportedFrameBytes else {
        throw ProtocolCapacityError(.exceedsMaximum, parameter: "frameCapacity")
    }
    guard ioValueCapacity >= 0 else {
        throw ProtocolCapacityError(.negativeCapacity, parameter: "ioValueCapacity")
    }
    guard ioValueCapacity <= frameCapacity,
          ioValueCapacity <= WireBufferConfig.maxPayloadSize else {
        throw ProtocolCapacityError(.exceedsMaximum, parameter: "ioValueCapacity")
    }
}
