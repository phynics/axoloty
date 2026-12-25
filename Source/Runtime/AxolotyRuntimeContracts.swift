// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@_spi(AxolotyProtocol) import AxolotyWire

/// A typed Call operation: its name, parameters and result.
public struct RuntimeCallContract<Parameters: Sendable, Output: Sendable>: Sendable {
    /// The operation name.
    public let operation: String
    let parameters: RuntimeValueCodec<Parameters>
    let output: RuntimeValueCodec<Output>

    /// Creates a contract.
    ///
    /// Parameter and result objects hold at most 256 top-level fields on
    /// `coaty/3` and 24 on `axoloty/1`. See ``RuntimeValueCodec``.
    ///
    /// - Parameters:
    ///   - operation: The operation name, 1 to 128 UTF-8 bytes without route separators.
    ///   - parameters: Codec for the Call parameters. It must write an object or an array.
    ///   - output: Codec for the Return result.
    /// - Throws: ``AxolotyError/invalidArgument(argument:reason:)`` for an
    ///   operation name the runtime would reject.
    public init(
        operation: String,
        parameters: RuntimeValueCodec<Parameters>,
        output: RuntimeValueCodec<Output>
    ) throws(AxolotyError) {
        guard RuntimeOperationValidation.isValidCallOperation(operation) else {
            throw .invalidArgument(argument: "operation", reason: "must contain 1 to 128 UTF-8 bytes and no route separators")
        }
        self.operation = operation
        self.parameters = parameters
        self.output = output
    }

    /// Makes a scoped request for this operation.
    ///
    /// The parameters are encoded when the request is submitted, for the
    /// transport's profile. A remote error reaches the caller as
    /// ``RuntimeTypedEventFailure/remote(code:message:)``, and a reply the
    /// codec refuses as ``RuntimeTypedEventFailure/undecodable(reason:)``.
    /// Submitting it throws ``RuntimeRequestError/notEncodable(reason:)`` when
    /// the parameters cannot be encoded.
    ///
    /// - Parameter parameters: The Call parameters.
    /// - Returns: The request.
    public func request(_ parameters: Parameters) -> RuntimeScopedRequest<Output> {
        let parameterCodec = self.parameters
        let outputCodec = output
        return RuntimeScopedRequest(
            capability: .call,
            operationName: operation,
            encode: RuntimeContractWire.requestEncoder { wire throws(RuntimeContractError) in
                try RuntimeContractWire.callPayload(parameters, using: parameterCodec, wire: wire)
            },
            decode: { payload, wire in
                RuntimeContractWire.returnResult(payload, using: outputCodec, wire: wire)
            }
        )
    }
}

/// A typed object family, identified by its `objectType`.
public struct RuntimeObjectContract<Object: Sendable>: Sendable {
    /// The Coaty object type.
    public let objectType: String
    let object: RuntimeValueCodec<Object>

    /// Creates a contract.
    ///
    /// - Parameters:
    ///   - objectType: The object type, 1 to 128 UTF-8 bytes without route separators.
    ///   - object: Codec for the complete object, including `objectId`,
    ///     `coreType`, `objectType` and `name`.
    /// - Throws: ``AxolotyError/invalidArgument(argument:reason:)`` for an
    ///   object type the runtime would reject.
    public init(objectType: String, object: RuntimeValueCodec<Object>) throws(AxolotyError) {
        guard RuntimeOperationValidation.isValidObjectType(objectType) else {
            throw .invalidArgument(argument: "objectType", reason: "must contain 1 to 128 UTF-8 bytes and no route separators")
        }
        self.objectType = objectType
        self.object = object
    }

    /// Makes an Advertise publication of one object.
    ///
    /// The codec writes the whole object; this contract adds no field to it.
    /// The object is checked as CoatyJS checks a Coaty object: `objectId`,
    /// `coreType`, `objectType` and `name`, and the types of the optional
    /// common fields. `objectId` must be a UUID. Fields that only one core type
    /// requires are not checked. An object that fails, has another `objectType`
    /// than ``objectType`` or has too many fields for ``RuntimeValueCodec`` makes
    /// ``AxolotyRuntime/publish(_:)`` throw
    /// ``RuntimePublicationError/notEncodable(reason:)``.
    ///
    /// **Advertise is not a state-update channel.** Without presence, this
    /// runtime rejects a second advertisement of one `objectId` as a duplicate
    /// until it publishes a ``deadvertisement(objectID:)`` for it. A peer may not
    /// see a repeat either; see the typed `observe` of ``AxolotyRuntime``.
    /// Publish changing state on a Channel, or withdraw the object first.
    ///
    /// - Parameter object: The object to advertise.
    /// - Returns: The publication.
    public func advertisement(_ object: Object) -> RuntimeTypedPublication {
        let codec = self.object
        let objectType = objectType
        return RuntimeTypedPublication(capability: .advertise, operationName: nil) { wire throws(RuntimeContractError) in
            try RuntimeContractWire.advertisePayload(object, using: codec, objectType: objectType, wire: wire)
        }
    }

    /// Makes a Deadvertise publication that withdraws one object.
    ///
    /// A graceful stop does not withdraw what ``advertisement(_:)`` announced, so
    /// withdraw it first. For an object that this runtime does not advertise,
    /// ``AxolotyRuntime/publish(_:)`` throws
    /// ``RuntimePublicationError/notAdmitted(_:)`` with the rejection
    /// `.protocol(.malformedFrame)`. The object's type is not checked. Do not
    /// withdraw the runtime's own identity: peers then see it leave.
    ///
    /// - Parameter objectID: The object's `objectId`.
    /// - Returns: The publication.
    public func deadvertisement(objectID: UUID16) -> RuntimeTypedPublication {
        RuntimeTypedPublication(capability: .deadvertise, operationName: nil) { wire throws(RuntimeContractError) in
            try RuntimeContractWire.deadvertisePayload(objectID: objectID, wire: wire)
        }
    }
}

/// A typed Channel: its identifier, object and optional private data.
///
/// A publication carries one object. Channel events with several `objects` are
/// not covered: publish a raw Channel payload for those.
public struct RuntimeChannelContract<Object: Sendable, PrivateData: Sendable>: Sendable {
    /// The Channel identifier.
    public let identifier: String
    let object: RuntimeValueCodec<Object>
    let privateData: RuntimeValueCodec<PrivateData>?

    /// Creates a contract with private data.
    ///
    /// - Parameters:
    ///   - identifier: The Channel identifier, 1 to 128 UTF-8 bytes without route separators.
    ///   - object: Codec for the complete object, including `objectId`,
    ///     `coreType`, `objectType` and `name`.
    ///   - privateData: Codec for the private data. It must write an object.
    /// - Throws: ``AxolotyError/invalidArgument(argument:reason:)`` for an
    ///   identifier the runtime would reject.
    public init(
        identifier: String,
        object: RuntimeValueCodec<Object>,
        privateData: RuntimeValueCodec<PrivateData>
    ) throws(AxolotyError) {
        try self.init(identifier: identifier, object: object, optional: privateData)
    }

    private init(
        identifier: String,
        object: RuntimeValueCodec<Object>,
        optional privateData: RuntimeValueCodec<PrivateData>?
    ) throws(AxolotyError) {
        // Channel identifiers and Call operations share one route filter rule.
        guard RuntimeOperationValidation.isValidCallOperation(identifier) else {
            throw .invalidArgument(argument: "identifier", reason: "must contain 1 to 128 UTF-8 bytes and no route separators")
        }
        self.identifier = identifier
        self.object = object
        self.privateData = privateData
    }

    /// Makes a Channel publication of one object.
    ///
    /// The object is checked as CoatyJS checks a Coaty object: `objectId`,
    /// `coreType`, `objectType` and `name`, and the types of the optional
    /// common fields. `objectId` must be a UUID. Fields that only one core type
    /// requires are not checked. An object that fails, or private data that is
    /// not an object, makes ``AxolotyRuntime/publish(_:)`` throw
    /// ``RuntimePublicationError/notEncodable(reason:)``.
    ///
    /// The object and the private data each hold at most 256 top-level fields on
    /// `coaty/3` and 24 on `axoloty/1`. See ``RuntimeValueCodec``.
    ///
    /// - Parameters:
    ///   - object: The object to publish.
    ///   - privateData: Private data, or `nil` to send none.
    /// - Returns: The publication.
    public func publication(_ object: Object, privateData: PrivateData? = nil) -> RuntimeTypedPublication {
        let objectCodec = self.object
        let privateCodec = self.privateData
        return RuntimeTypedPublication(capability: .channel, operationName: identifier) { wire throws(RuntimeContractError) in
            try RuntimeContractWire.channelPayload(
                object, using: objectCodec,
                privateData: privateData, using: privateCodec,
                wire: wire
            )
        }
    }
}

extension RuntimeChannelContract where PrivateData == Never {
    /// Creates a contract without private data.
    ///
    /// - Parameters:
    ///   - identifier: The Channel identifier, 1 to 128 UTF-8 bytes without route separators.
    ///   - object: Codec for the complete object, including `objectId`,
    ///     `coreType`, `objectType` and `name`.
    /// - Throws: ``AxolotyError/invalidArgument(argument:reason:)`` for an
    ///   identifier the runtime would reject.
    public init(identifier: String, object: RuntimeValueCodec<Object>) throws(AxolotyError) {
        try self.init(identifier: identifier, object: object, optional: nil)
    }
}

/// A typed publication, encoded when it is published.
///
/// Make one with ``RuntimeObjectContract`` or ``RuntimeChannelContract``. A value
/// can be submitted again, and the event family's admission rules then apply. A
/// Channel publication repeats freely. Without presence, a second advertisement
/// of one `objectId` is rejected as a duplicate until a Deadvertise.
public struct RuntimeTypedPublication: Sendable {
    let capability: ProtocolCapability
    let operationName: String?
    let encode: @Sendable (WireCodec) throws(RuntimeContractError) -> [UInt8]
}

/// Why a typed publication was not submitted.
public enum RuntimePublicationError: Error, Sendable, Equatable {
    /// The value could not be encoded. Nothing was submitted.
    case notEncodable(reason: String)
    /// The runtime did not admit the publication. Nothing was submitted.
    case notAdmitted(RuntimeAdmissionError)
}

extension AxolotyRuntime {
    /// Encodes a publication for the transport's profile, then publishes it.
    ///
    /// Encoding runs on the caller's task. When this returns, the runtime has
    /// admitted the publication. That does not prove transport handoff,
    /// delivery, or processing.
    ///
    /// While the runtime is reconnecting, a publication is only queued. The
    /// runtime checks it after the reconnect. If it then refuses it, only a
    /// diagnostic says so.
    ///
    /// - Parameter publication: The typed publication.
    /// - Throws: ``RuntimePublicationError`` when the value cannot be encoded
    ///   or the runtime refuses it. Nothing is submitted then.
    public func publish(_ publication: RuntimeTypedPublication) async throws(RuntimePublicationError) {
        let operation = try encodedOperation(publication)
        try Self.requireAdmission(await publish(operation))
    }

    /// Encodes a publication, and waits for room when the queue is full.
    ///
    /// ``publish(_:)`` throws at once in that case. The publications that wait
    /// keep their order. Another publication that does not wait can go before
    /// them. Otherwise this does the same as ``publish(_:)``.
    ///
    /// - Parameters:
    ///   - publication: The typed publication.
    ///   - limit: The longest time to wait. Zero does not wait.
    /// - Throws: ``RuntimePublicationError`` when the value cannot be encoded or
    ///   the runtime refuses it. The rejection is `capacityExceeded` when there
    ///   was no room in time, when the task was cancelled, or when
    ///   ``RuntimeCapacities/dispatch`` publications wait already. Nothing is
    ///   submitted then.
    public func publish(
        _ publication: RuntimeTypedPublication, waitingAtMost limit: Duration
    ) async throws(RuntimePublicationError) {
        let deadline = ContinuousClock.now.advanced(by: limit)
        let operation = try encodedOperation(publication)
        try Self.requireAdmission(await executor.publish(operation, waitingUntil: deadline))
    }

    private func encodedOperation(
        _ publication: RuntimeTypedPublication
    ) throws(RuntimePublicationError) -> RuntimeOperation {
        let payload: [UInt8]
        do throws(RuntimeContractError) {
            payload = try publication.encode(executor.contractCodec)
        } catch {
            switch error {
            case .notEncodable(let reason), .undecodable(let reason):
                throw .notEncodable(reason: reason)
            }
        }
        return RuntimeOperation(
            capability: publication.capability,
            sourceID: executor.definition.sourceID,
            payload: payload,
            operationName: publication.operationName
        )
    }

    private static func requireAdmission(_ receipt: RuntimeReceipt) throws(RuntimePublicationError) {
        do throws(RuntimeAdmissionError) {
            try receipt.requireAdmission()
        } catch {
            throw .notAdmitted(error)
        }
    }
}

extension ProtocolExecutor {
    /// The codec that typed contracts use: the transport's profile and the
    /// processor's payload bound.
    nonisolated var contractCodec: WireCodec {
        WireCodec(profile: wireProfile, maximumPayloadBytes: definition.capacities.protocolMaximumPayloadBytes)
    }
}

/// One decoded Call delivered to a typed responder.
public struct RuntimeCallInvocation<Parameters: Sendable>: Sendable {
    /// The decoded parameters.
    public let parameters: Parameters
    /// The caller's source identity.
    public let sourceID: UUID16
    /// The Call correlation.
    public let correlationID: UUID16
}

/// What a typed responder answers.
///
/// A remote error Return is limited to 1,024 bytes, as for raw handlers. A
/// longer message raises `handlerFailed` and sends no Return.
public enum RuntimeCallReply<Output: Sendable>: Sendable {
    /// Returns a result.
    case response(Output)
    /// Sends no Return.
    case noResponse
    /// Returns a remote error.
    case remoteError(code: Int, message: String)
}

/// A typed handler that threw an error.
struct RuntimeCallHandlerFailure: Error {
    let detail: String
    /// The error reply for the requester, or `nil` to send none.
    let reply: [UInt8]?
}

extension RuntimeBuilder {
    /// Registers a typed responder for one Call operation.
    ///
    /// The handler runs on its own task, as do both codecs. A Call context
    /// filter is not passed to the handler. Registrations are matched in order,
    /// so an earlier handler for any Call takes this operation's Calls.
    ///
    /// When `handler` throws, the caller receives a Return with error code
    /// -32603 and the message `Internal error`. The text of the thrown error
    /// stays in the local `handlerFailed` diagnostic.
    ///
    /// These cases send no Return and raise a diagnostic, so the caller waits
    /// for its deadline: a handler that throws because it was cancelled,
    /// parameters that cannot be decoded, a result that cannot be encoded, and a
    /// Call that arrives while `maximumConcurrentInvocations` handlers run.
    ///
    /// - Note: A Call reaches every provider of the operation. One provider that
    ///   fails can answer before another succeeds, so a caller with several
    ///   providers should accept only the replies it wants, with the `accepting`
    ///   argument of ``AxolotyRuntime/first(_:accepting:deadline:isolation:)``.
    ///
    /// - Parameters:
    ///   - contract: The operation.
    ///   - maximumConcurrentInvocations: How many Calls run at once. The
    ///     runtime's ``RuntimeCapacities/handlersInFlight`` caps it. Pass 1 for a
    ///     handler that must not run concurrently.
    ///   - handler: Answers one decoded Call.
    /// - Returns: The registration index in the finished definition.
    /// - Throws: ``AxolotyError`` when validation or capacity checks fail.
    @discardableResult
    public mutating func respond<Parameters, Output>(
        to contract: RuntimeCallContract<Parameters, Output>,
        maximumConcurrentInvocations: Int = 4,
        handler: @escaping @Sendable (RuntimeCallInvocation<Parameters>) async throws
            -> RuntimeCallReply<Output>
    ) throws(AxolotyError) -> Int {
        let parameterCodec = contract.parameters
        let outputCodec = contract.output
        return try registerTyped(
            .call, operation: contract.operation, maximumConcurrentInvocations: maximumConcurrentInvocations
        ) { invocation in
            guard let request = invocation.request else { return .noResponse }
            let call = RuntimeCallInvocation(
                parameters: try RuntimeContractWire.callParameters(
                    request.payload, using: parameterCodec, wire: invocation.codec
                ),
                sourceID: request.sourceID, correlationID: request.correlationID
            )
            switch try await invocation.runTypedHandler({ try await handler(call) }) {
            case .response(let output):
                return .response(try RuntimeContractWire.returnPayload(output, using: outputCodec, wire: invocation.codec))
            case .noResponse:
                return .noResponse
            case .remoteError(let code, let message):
                return .response(try RuntimeContractWire.remoteErrorPayload(
                    code: code, message: message, wire: invocation.codec
                ))
            }
        }
    }
}
