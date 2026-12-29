// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire

/// Reasons a static definition cannot be constructed.
public enum StaticRuntimeDefinitionError: Error, Sendable {
    /// A capacity or limit is outside the fixed storage bounds.
    case capacity(ProtocolCapacityError)
    /// Presence was requested for a non-`axoloty/1` profile.
    case presence(ProtocolPresenceConfigurationError)
}

/// Fixed configuration consumed exactly once by a static runtime.
public struct StaticRuntimeDefinition<let payloadCapacity: Int>: ~Copyable {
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
    /// Payload storage ceiling. An explicit codec limit can lower admission.
    public var maximumPayloadBytes: Int { payloadCapacity }
    /// Payload storage ceiling for this definition specialization.
    public static var maximumPayloadBytes: Int { payloadCapacity }

    /// Creates a bounded static definition.
    ///
    /// - Parameters:
    ///   - registryID: Source for IO advertisements and registry identity for handle validation.
    ///   - capabilities: Families accepted by this binding.
    ///   - maximumObjects: Optional maximum number of simultaneously advertised objects.
    ///   - maximumPendingCorrelations: Optional maximum number of outstanding request correlations.
    ///   - wireCodec: The wire profile this binding reads and writes. The
    ///     default is the sealed `coaty/3` JSON profile.
    /// - Throws: ``ProtocolCapacityError`` if the payload specialization is
    ///   outside the wire payload bound.
    public init(
        registryID: ObjectID,
        capabilities: ProtocolCapabilities = .coatyCore3,
        maximumObjects: Int? = nil,
        maximumPendingCorrelations: Int? = nil,
        wireCodec: WireCodec = WireCodec(profile: .coaty3JSON)
    ) throws(ProtocolCapacityError) {
        guard payloadCapacity >= 0 else {
            throw ProtocolCapacityError(.negativeCapacity, parameter: "payloadCapacity")
        }
        guard payloadCapacity <= WireBufferConfig.maxPayloadSize else {
            throw ProtocolCapacityError(.exceedsMaximum, parameter: "payloadCapacity")
        }
        self.registryID = registryID
        self.capabilities = capabilities
        self.maximumObjects = maximumObjects
        self.maximumPendingCorrelations = maximumPendingCorrelations
        self.wireCodec = wireCodec
        self.presencePolicy = .disabled
    }

    /// Creates a bounded static definition with an explicit presence policy.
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
    ///   the payload bound or presence is requested for another profile.
    public init(
        registryID: ObjectID,
        capabilities: ProtocolCapabilities = .coatyCore3,
        maximumObjects: Int? = nil,
        maximumPendingCorrelations: Int? = nil,
        wireCodec: WireCodec = WireCodec(profile: .coaty3JSON),
        presencePolicy: ProtocolPresencePolicy
    ) throws(StaticRuntimeDefinitionError) {
        guard payloadCapacity >= 0 else {
            throw .capacity(ProtocolCapacityError(.negativeCapacity, parameter: "payloadCapacity"))
        }
        guard payloadCapacity <= WireBufferConfig.maxPayloadSize else {
            throw .capacity(ProtocolCapacityError(.exceedsMaximum, parameter: "payloadCapacity"))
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

/// A synchronous, fixed-storage runtime for Embedded Swift.
///
/// One runtime owns exactly one ``ProtocolProcessor`` and one inline action
/// owning action sink. Callers may return from frame or local-operation
/// processing before draining because the sink deep-copies every borrowed
/// byte. Drained views remain valid only during the synchronous visitor. No
/// task, actor, Foundation value, or heap-backed registry is part of this
/// runtime.
public struct StaticRuntime<let capacity: Int, let payloadCapacity: Int>: ~Copyable {
    var core: StaticRuntimeCore<capacity, payloadCapacity, payloadCapacity>

    var registryID: ObjectID { core.registryID }
    var ioRegistry: StaticIoEndpointRegistry<capacity, payloadCapacity> {
        _read { yield core.ioRegistry }
    }

    /// Creates a runtime with a sealed capability profile and fixed limits.
    ///
    /// This initializer always disables presence; use a
    /// ``StaticRuntimeDefinition`` with an enabled presence policy to opt in.
    ///
    /// - Important: The only route it classifies as external is
    ///   `external/wire-compat-v1/io-external-1`, the CoatyJS compatibility
    ///   fixture. 1.x keeps this default. Use
    ///   ``init(definition:routeClassifier:)`` to name your own external IO
    ///   route.
    ///
    /// - Parameters:
    ///   - registryID: Source for IO advertisements and registry identity for handle validation.
    ///   - capabilities: Families accepted by this binding.
    ///   - maximumObjects: Maximum simultaneous advertised objects.
    ///   - maximumPendingCorrelations: Maximum outstanding request correlations.
    ///   - wireCodec: The wire profile this binding reads and writes. The
    ///     default is the sealed `coaty/3` JSON profile.
    /// - Throws: ``ProtocolCapacityError`` if a caller-supplied limit is
    ///   negative or exceeds the runtime's fixed storage capacity.
    public init(
        registryID: ObjectID,
        capabilities: ProtocolCapabilities = .coatyCore3,
        maximumObjects: Int = capacity,
        maximumPendingCorrelations: Int = capacity,
        wireCodec: WireCodec = WireCodec(profile: .coaty3JSON)
    ) throws(ProtocolCapacityError) {
        guard payloadCapacity >= 0 else {
            throw ProtocolCapacityError(.negativeCapacity, parameter: "payloadCapacity")
        }
        guard payloadCapacity <= WireBufferConfig.maxPayloadSize else {
            throw ProtocolCapacityError(.exceedsMaximum, parameter: "payloadCapacity")
        }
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
    public init(
        definition: consuming StaticRuntimeDefinition<payloadCapacity>,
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

    /// Binds both directions to a local route budget. The binding must use
    /// the same namespace length when rendering the drained publications.
    ///
    /// - Parameters:
    ///   - definition: Capabilities and frame storage selected for this image.
    ///   - routeClassifier: Binding-owned classifier for external routes.
    ///   - routeBudget: Namespace length and maximum encoded topic length.
    /// - Throws: `ProtocolRouteError` if a declared family cannot fit.
    @_spi(AxolotyExperimental)
    public init(
        definition: consuming StaticRuntimeDefinition<payloadCapacity>,
        routeClassifier: ExactProtocolRouteClassifier,
        routeBudget: ProtocolRouteBudget
    ) throws(ProtocolRouteError) {
        try routeBudget.validate(definition.capabilities, profile: definition.wireCodec.profile)
        self.init(definition: definition, routeClassifier: routeClassifier)
        core.processor.routeBudget = routeBudget
    }

    /// The processor's fixed-storage state observation.
    public var state: ProtocolStateSnapshot { core.state }

    /// Copies the identity-bearing processor state into caller-owned storage.
    ///
    /// This projection is intended for bounded diagnostics and conformance
    /// traces. It does not expose the processor or retain any borrowed value.
    public func copyState(into projection: inout ProtocolFixedStateSnapshot<capacity>) {
        core.copyState(into: &projection)
    }

    /// Payload storage ceiling. An explicit codec limit can lower admission.
    public var maximumPayloadBytes: Int { payloadCapacity }
    /// Maximum payload accepted by this runtime specialization.
    public static var maximumPayloadBytes: Int { payloadCapacity }

    /// Registers a synchronous numeric-context handler.
    public mutating func register(
        selector: ProtocolSubscriptionSelector,
        key: ByteSlice? = nil,
        handler: ProtocolHandlerEntry
    ) throws(ProtocolError) -> ProtocolSubscriptionToken {
        try core.register(selector: selector, key: key, handler: handler)
    }

    /// Removes a previously registered handler.
    public mutating func unregister(_ token: ProtocolSubscriptionToken) -> ProtocolUnregisterOutcome {
        core.unregister(token)
    }

    /// Processes one local operation and retains its action until ``drain``.
    public mutating func send(
        _ operation: ProtocolLocalOperation,
        nowMS: UInt32 = 0
    ) -> ProtocolProcessOutcome {
        core.send(operation, nowMS: nowMS)
    }

    /// Processes one inbound frame and retains its action until ``drain``.
    public mutating func receive(
        _ frame: BorrowedProtocolFrame,
        nowMS: UInt32
    ) -> ProtocolProcessOutcome {
        core.receive(frame, nowMS: nowMS)
    }

    /// Parses one caller-owned topic and payload synchronously, then routes
    /// the borrowed frame through the shared processor. The input buffers are
    /// borrowed only for the duration of this call.
    public mutating func receive(
        topic: ByteSlice,
        payload: ByteSlice,
        nowMS: UInt32
    ) -> ProtocolProcessOutcome {
        core.receive(topic: topic, payload: payload, nowMS: nowMS)
    }

    /// Processes one inbound frame with a binding-owned route classifier.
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

    /// Processes one local operation with a binding-owned route classifier.
    public mutating func send<Classifier: ProtocolRouteClassifier>(
        _ operation: ProtocolLocalOperation,
        nowMS: UInt32 = 0,
        classifier: Classifier
    ) -> ProtocolProcessOutcome {
        core.send(operation, nowMS: nowMS, classifier: classifier)
    }

    /// Expires all requests whose caller-supplied deadlines have elapsed.
    public mutating func expire(nowMS: UInt32) -> Bool {
        core.expire(nowMS: nowMS)
    }

    /// Cancels one local request without emitting a wire operation.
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
    @discardableResult
    public mutating func drain(_ body: (BorrowedProtocolAction) -> Void) -> Int {
        core.drain(body)
    }
}

/// A one-object saturation and atomicity preset.
///
/// Lifecycle batches can retain three actions. Ordinary publication fan-out
/// remains limited to one slot, so a canonical
/// Advertise (single `ADV:<coreType>` publication) fits, whereas a
/// non-canonical Advertise (two publications: `ADV:<coreType>` and
/// `ADV::<objectType>`) is rejected atomically with
/// ``ProtocolError/Code/capacityExceeded`` before mutating protocol state.
public typealias StaticRuntimeTiny = StaticRuntime<1, 2048>

/// The fixed ESP32-C6 runtime preset.
public typealias StaticRuntimeESP32C6 = StaticRuntime<16, 2048>

/// A larger host-only static runtime test preset.
public typealias StaticRuntimeHostTest = StaticRuntime<64, 2048>

/// The default static device runtime.
public typealias AxolotyStaticRuntime = StaticRuntimeESP32C6
