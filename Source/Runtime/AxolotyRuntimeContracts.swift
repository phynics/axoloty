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
            encode: { (wire: WireCodec) throws(RuntimeRequestError) -> [UInt8] in
                do throws(RuntimeContractError) {
                    return try RuntimeContractWire.callPayload(parameters, using: parameterCodec, wire: wire)
                } catch {
                    switch error {
                    case .notEncodable(let reason), .undecodable(let reason):
                        throw .notEncodable(reason: reason)
                    }
                }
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
    ///
    /// - Parameter object: The object to advertise.
    /// - Returns: The publication.
    public func advertisement(_ object: Object) -> RuntimeTypedPublication {
        let codec = self.object
        return RuntimeTypedPublication(capability: .advertise, operationName: nil) { wire throws(RuntimeContractError) in
            try RuntimeContractWire.advertisePayload(object, using: codec, wire: wire)
        }
    }
}

/// A typed Channel: its identifier and the value carried as `privateData`.
public struct RuntimeChannelContract<Value: Sendable>: Sendable {
    /// The Channel identifier.
    public let identifier: String
    let privateData: RuntimeValueCodec<Value>

    /// Creates a contract.
    ///
    /// A publication carries the value as `privateData`, without `object` or
    /// `objects`. CoatyJS subscribers reject such a Channel event; publish a raw
    /// Channel payload that carries an object to reach them.
    ///
    /// - Parameters:
    ///   - identifier: The Channel identifier, 1 to 128 UTF-8 bytes without route separators.
    ///   - privateData: Codec for the value. It must write an object.
    /// - Throws: ``AxolotyError/invalidArgument(argument:reason:)`` for an
    ///   identifier the runtime would reject.
    public init(identifier: String, privateData: RuntimeValueCodec<Value>) throws(AxolotyError) {
        // Channel identifiers and Call operations share one route filter rule.
        guard RuntimeOperationValidation.isValidCallOperation(identifier) else {
            throw .invalidArgument(argument: "identifier", reason: "must contain 1 to 128 UTF-8 bytes and no route separators")
        }
        self.identifier = identifier
        self.privateData = privateData
    }

    /// Makes a Channel publication of one value.
    ///
    /// - Parameter value: The value to publish.
    /// - Returns: The publication.
    public func publication(_ value: Value) -> RuntimeTypedPublication {
        let codec = privateData
        return RuntimeTypedPublication(capability: .channel, operationName: identifier) { wire throws(RuntimeContractError) in
            try RuntimeContractWire.channelPayload(value, using: codec, wire: wire)
        }
    }
}

/// A typed publication, encoded when it is published.
///
/// Make one with ``RuntimeObjectContract/advertisement(_:)`` or
/// ``RuntimeChannelContract/publication(_:)``. One value can be published any
/// number of times.
public struct RuntimeTypedPublication: Sendable {
    let capability: ProtocolCapability
    let operationName: String?
    let encode: @Sendable (WireCodec) throws(RuntimeContractError) -> [UInt8]
}

/// Why a typed publication was not submitted.
public enum RuntimePublicationError: Error, Sendable, Equatable {
    /// The value could not be encoded. Nothing was submitted.
    case notEncodable(reason: String)
}

extension AxolotyRuntime {
    /// Encodes a publication for the transport's profile, then publishes it.
    ///
    /// Encoding runs on the caller's task. Admission is on the receipt, as for
    /// the raw publish calls, and admission does not prove transport handoff,
    /// delivery, or processing.
    ///
    /// - Parameter publication: The typed publication.
    /// - Returns: The admission receipt.
    /// - Throws: ``RuntimePublicationError`` when the value cannot be encoded.
    ///   Nothing is submitted then.
    public func publish(
        _ publication: RuntimeTypedPublication
    ) async throws(RuntimePublicationError) -> RuntimeReceipt {
        let payload: [UInt8]
        do throws(RuntimeContractError) {
            payload = try publication.encode(executor.contractCodec)
        } catch {
            switch error {
            case .notEncodable(let reason), .undecodable(let reason):
                throw .notEncodable(reason: reason)
            }
        }
        return await publish(RuntimeOperation(
            capability: publication.capability,
            sourceID: executor.definition.sourceID,
            payload: payload,
            operationName: publication.operationName
        ))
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
public enum RuntimeCallReply<Output: Sendable>: Sendable {
    /// Returns a result.
    case response(Output)
    /// Sends no Return.
    case noResponse
    /// Returns a remote error.
    case remoteError(code: UInt16, message: String)
}

extension RuntimeBuilder {
    /// Registers a typed responder for one Call operation.
    ///
    /// The handler runs on its own task, as do both codecs. Parameters that
    /// cannot be decoded, and a result that cannot be encoded, raise the
    /// `handlerFailed` diagnostic and send no Return. A Call context filter is
    /// not passed to the handler. Registrations are matched in order, so an
    /// earlier handler for any Call takes this operation's Calls.
    ///
    /// - Parameters:
    ///   - contract: The operation.
    ///   - maximumConcurrentInvocations: The handler's in-flight bound.
    ///   - handler: Answers one decoded Call.
    /// - Returns: The registration index in the finished definition.
    /// - Throws: ``AxolotyError`` when validation or capacity checks fail.
    @discardableResult
    public mutating func respond<Parameters, Output>(
        to contract: RuntimeCallContract<Parameters, Output>,
        maximumConcurrentInvocations: Int = 1,
        handler: @escaping @Sendable (RuntimeCallInvocation<Parameters>) async throws
            -> RuntimeCallReply<Output>
    ) throws -> Int {
        let parameterCodec = contract.parameters
        let outputCodec = contract.output
        return try respond(
            to: ProtocolCapability.call,
            operation: contract.operation,
            maximumConcurrentInvocations: maximumConcurrentInvocations
        ) { invocation in
            let routingKey: ProtocolRoutingKey
            let payload: [UInt8]
            switch invocation.action {
            case .deliver(let value): (routingKey, payload) = (value.routingKey, value.payload)
            case .publish(let value): (routingKey, payload) = (value.routingKey, value.payload)
            case .associationChanged(let value):
                (routingKey, payload) = (value.delivery.routingKey, value.delivery.payload)
            case .externalRouteActivated, .externalRouteDeactivated: return .noResponse
            }
            guard let correlationID = routingKey.correlationID else { return .noResponse }
            let parameters = try RuntimeContractWire.callParameters(
                payload, using: parameterCodec, wire: invocation.codec
            )
            let reply = try await handler(RuntimeCallInvocation(
                parameters: parameters, sourceID: routingKey.sourceID, correlationID: correlationID
            ))
            switch reply {
            case .response(let output):
                return .response(try RuntimeContractWire.returnPayload(output, using: outputCodec, wire: invocation.codec))
            case .noResponse:
                return .noResponse
            case .remoteError(let code, let message):
                return .remoteError(code: code, message: message)
            }
        }
    }
}
