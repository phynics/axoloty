// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@_spi(AxolotyRuntimeAdapter) import AxolotyWire

/// One Discover delivered to a typed responder.
public struct RuntimeDiscoveryInvocation: Sendable {
    /// The `objectId` of the wanted object, or `nil` when any object of the
    /// contract's type answers the request.
    public let objectID: UUID16?
    /// The requester's source identity.
    public let sourceID: UUID16
    /// The Discover correlation.
    public let correlationID: UUID16
}

/// One Query delivered to a typed responder.
public struct RuntimeQueryInvocation: Sendable {
    /// The requester's source identity.
    public let sourceID: UUID16
    /// The Query correlation.
    public let correlationID: UUID16
}

extension RuntimeBuilder {
    /// Registers a typed responder for Discover requests of one object type.
    ///
    /// The runtime reads the request before it starts a handler, and starts the
    /// first registration that matches, in registration order. This responder
    /// matches a request that:
    ///
    /// - lists the contract's `objectType` in its `objectTypes`, with or without
    ///   an `objectId`, or
    /// - carries an `objectId` alone.
    ///
    /// A request with an `externalId` or `coreTypes` never matches, nor does an
    /// `objectId` that is not a UUID. A raw Discover handler that is registered
    /// later gets those requests. A raw Discover handler that is registered
    /// earlier, also one that a module such as SensorThings adds, takes every
    /// Discover.
    ///
    /// An `objectId` alone does not tell the object's type. With several typed
    /// Discover responders, the runtime asks them one after another, in
    /// registration order, until one returns an object or throws. Return `nil`
    /// for an identifier that you do not know, so that the next one is asked. A
    /// responder that runs `maximumConcurrentInvocations` handlers ends the
    /// sequence, and so does a raw Discover handler, which is not asked.
    ///
    /// The handler runs on its own task and returns one object, which is checked
    /// as for ``RuntimeObjectContract/advertisement(_:)``. Return `nil` to send
    /// no Resolve. When the request has an `objectID`, only the object with that
    /// identifier can be sent.
    ///
    /// When `handler` throws, the requester receives a Resolve that reports the
    /// error code -32603 and the message `Internal error`. The text of the
    /// thrown error stays in the local `handlerFailed` diagnostic. A Discover
    /// reaches every provider, so return `nil` for an object that you do not have.
    ///
    /// A handler that throws because it was cancelled, an object that cannot be
    /// sent, and a request that arrives while `maximumConcurrentInvocations`
    /// handlers run send nothing and raise a diagnostic. A request that no registration matches is not
    /// answered and raises none. In all these cases the requester waits for its
    /// deadline.
    ///
    /// - Parameters:
    ///   - contract: The object type.
    ///   - maximumConcurrentInvocations: How many requests run at once. The
    ///     runtime's ``RuntimeCapacities/handlersInFlight`` caps it. Pass 1 for a
    ///     handler that must not run concurrently.
    ///   - handler: Answers one Discover with an object, or with `nil`.
    /// - Returns: The registration index in the finished definition.
    /// - Throws: ``AxolotyError`` when validation or capacity checks fail.
    @discardableResult
    public mutating func respondToDiscovery<Object>(
        of contract: RuntimeObjectContract<Object>,
        maximumConcurrentInvocations: Int = 4,
        handler: @escaping @Sendable (RuntimeDiscoveryInvocation) async throws -> Object?
    ) throws(AxolotyError) -> Int {
        let codec = contract.object
        let objectType = contract.objectType
        return try registerTyped(
            .discover, objectType: objectType, maximumConcurrentInvocations: maximumConcurrentInvocations
        ) { invocation in
            guard let request = invocation.request else { return .noResponse }
            let objectID = try RuntimeContractWire.discoveredObjectID(request.payload, wire: invocation.codec)
            let discovery = RuntimeDiscoveryInvocation(
                objectID: objectID, sourceID: request.sourceID, correlationID: request.correlationID
            )
            guard let object = try await invocation.runTypedHandler({ try await handler(discovery) }) else {
                return .noResponse
            }
            return .response(try RuntimeContractWire.resolvePayload(
                object, using: codec, objectType: objectType, objectID: objectID, wire: invocation.codec
            ))
        }
    }

    /// Registers a typed responder for Query requests of one object type.
    ///
    /// The runtime reads the request before it starts a handler, and starts the
    /// first registration that matches, in registration order. This responder
    /// matches a request that lists the contract's `objectType` in its
    /// `objectTypes`. A request with `coreTypes`, an `objectFilter` or
    /// `objectJoinConditions` never matches, because the handler could not apply
    /// them. A raw Query handler that is registered later gets those requests. A
    /// raw Query handler that is registered earlier, also one that a module such
    /// as SensorThings adds, takes every Query.
    ///
    /// The handler runs on its own task and returns the objects of one Retrieve,
    /// each checked as for ``RuntimeObjectContract/advertisement(_:)``. An empty
    /// array sends a Retrieve without objects, and `nil` sends none. All objects
    /// must fit one payload, and ``RuntimeObjectContract/query()`` reads at most
    /// 512 objects on `coaty/3`. When a request lists several types, only the
    /// first matching registration answers.
    ///
    /// When `handler` throws, the requester receives a Retrieve that reports the
    /// error code -32603 and the message `Internal error`. The text of the
    /// thrown error stays in the local `handlerFailed` diagnostic.
    ///
    /// A handler that throws because it was cancelled, objects that cannot be
    /// sent, and a request that arrives while `maximumConcurrentInvocations`
    /// handlers run send nothing and raise a diagnostic. A request that no registration matches is not
    /// answered and raises none. In all these cases the requester waits for its
    /// deadline.
    ///
    /// - Parameters:
    ///   - contract: The object type.
    ///   - maximumConcurrentInvocations: How many requests run at once. The
    ///     runtime's ``RuntimeCapacities/handlersInFlight`` caps it. Pass 1 for a
    ///     handler that must not run concurrently.
    ///   - handler: Answers one Query with its objects, or with `nil`.
    /// - Returns: The registration index in the finished definition.
    /// - Throws: ``AxolotyError`` when validation or capacity checks fail.
    @discardableResult
    public mutating func respondToQuery<Object>(
        of contract: RuntimeObjectContract<Object>,
        maximumConcurrentInvocations: Int = 4,
        handler: @escaping @Sendable (RuntimeQueryInvocation) async throws -> [Object]?
    ) throws(AxolotyError) -> Int {
        let codec = contract.object
        let objectType = contract.objectType
        return try registerTyped(
            .query, objectType: objectType, maximumConcurrentInvocations: maximumConcurrentInvocations
        ) { invocation in
            guard let request = invocation.request else { return .noResponse }
            let query = RuntimeQueryInvocation(sourceID: request.sourceID, correlationID: request.correlationID)
            guard let objects = try await invocation.runTypedHandler({ try await handler(query) }) else {
                return .noResponse
            }
            return .response(try RuntimeContractWire.retrievePayload(
                objects, using: codec, objectType: objectType, wire: invocation.codec
            ))
        }
    }

    /// Registers a typed responder, capped by the runtime's handler limit.
    mutating func registerTyped(
        _ capability: ProtocolCapability, operation: String? = nil, objectType: String? = nil,
        maximumConcurrentInvocations: Int,
        handler: @escaping @Sendable (RuntimeInvocation) async throws -> RuntimeHandlerResult
    ) throws(AxolotyError) -> Int {
        var registration = RuntimeHandlerRegistration(
            capability: capability,
            operation: operation,
            maximumConcurrentInvocations: min(maximumConcurrentInvocations, capacities.handlersInFlight),
            handler: handler
        )
        registration.objectType = objectType
        do {
            return try register(registration)
        } catch let error as AxolotyError {
            throw error
        } catch {
            // `register` only throws `AxolotyError`; its signature is untyped.
            throw .caught(error)
        }
    }
}

extension RuntimeInvocation {
    /// The request that a typed responder answers.
    var request: (sourceID: UUID16, correlationID: UUID16, payload: [UInt8])? {
        guard case .deliver(let delivery) = action,
              let correlationID = delivery.routingKey.correlationID else { return nil }
        return (delivery.routingKey.sourceID, correlationID, delivery.payload)
    }

    /// Runs a typed handler. An error it throws is reported to the requester
    /// without its text, unless the handler was cancelled.
    func runTypedHandler<Reply: Sendable>(
        _ handler: () async throws -> Reply
    ) async throws -> Reply {
        do {
            return try await handler()
        } catch {
            let isCancelled = Task.isCancelled || error is CancellationError
            throw RuntimeCallHandlerFailure(
                detail: runtimeErrorDetail(error),
                reply: isCancelled ? nil : try RuntimeContractWire.remoteErrorPayload(
                    code: -32603, message: "Internal error", answering: action.capability, wire: codec
                )
            )
        }
    }
}

// MARK: - Replies

extension RuntimeContractWire {
    /// The `objectId` of a Discover, or `nil` when it has none.
    static func discoveredObjectID(
        _ payload: [UInt8], wire: WireCodec
    ) throws(RuntimeContractError) -> UUID16? {
        try withEnvelope(payload, wire: wire) { reader, _ in reader.readUUID("objectId") }
    }

    /// A Resolve of `value`, which must be the object with `objectID` when that is given.
    static func resolvePayload<Value>(
        _ value: Value, using codec: RuntimeValueCodec<Value>, objectType: String,
        objectID: UUID16?, wire: WireCodec
    ) throws(RuntimeContractError) -> [UInt8] {
        let object = try contractObject(value, using: codec, objectType: objectType, wire: wire)
        if let objectID {
            let actual = try withEnvelope(object, wire: wire) { reader, _ in reader.readUUID("objectId") }
            guard actual == objectID else {
                throw .notEncodable(reason: "the object's objectId is not the requested one")
            }
        }
        return try envelope(wire) {
            .resolve(try OwnedResolveWireData(codec: wire, object: object, relatedObjects: nil, privateData: nil))
        }
    }

    /// A Retrieve of `values`.
    static func retrievePayload<Value>(
        _ values: [Value], using codec: RuntimeValueCodec<Value>, objectType: String, wire: WireCodec
    ) throws(RuntimeContractError) -> [UInt8] {
        let isJSON = wire.profile == .coaty3JSON
        // Each object is encoded on its own, so the array is put together here.
        var array = isJSON ? [UInt8(ascii: "[")] : try cborArrayHead(values.count)
        for (index, value) in values.enumerated() {
            if isJSON, index > 0 { array.append(UInt8(ascii: ",")) }
            array += try contractObject(value, using: codec, objectType: objectType, wire: wire)
            guard array.count <= wire.maximumPayloadBytes else {
                throw .notEncodable(reason: "the objects do not fit one Retrieve")
            }
        }
        if isJSON { array.append(UInt8(ascii: "]")) }
        let objects = array
        return try envelope(wire) {
            .retrieve(try OwnedRetrieveWireData(codec: wire, objects: objects, privateData: nil))
        }
    }

    private static func cborArrayHead(_ count: Int) throws(RuntimeContractError) -> [UInt8] {
        var head = [UInt8](repeating: 0, count: 9)
        let written = head.withUnsafeMutableBufferPointer { buffer -> Int? in
            guard let base = buffer.baseAddress else { return nil }
            var writer = CBORWriter(buffer: base, capacity: buffer.count)
            guard (try? writer.writeArrayHeader(count)) != nil else { return nil }
            return writer.position
        }
        guard let length = written else { throw .notEncodable(reason: "the array head could not be encoded") }
        return Array(head.prefix(length))
    }
}
