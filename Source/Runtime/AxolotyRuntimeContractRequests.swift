// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) @_spi(AxolotyProtocol) import AxolotyWire
import Foundation

extension RuntimeObjectContract {
    /// Makes a Discover request for objects of ``objectType``.
    ///
    /// Each Resolve reply carries one object. An object of another
    /// `objectType`, or one the codec refuses, is
    /// ``RuntimeTypedEventFailure/undecodable(reason:)``. Related objects and
    /// private data of a Resolve are not delivered. A Resolve must carry an
    /// object, so one with only related objects never reaches this request.
    ///
    /// A Resolve with no object or an empty one, whose `privateData` has an
    /// integer `code` and a string `message`, is
    /// ``RuntimeTypedEventFailure/remote(code:message:)``. A raw handler's
    /// ``RuntimeHandlerResult/remoteError(code:message:)`` answers in that form.
    ///
    /// - Returns: The request.
    public func discovery() -> RuntimeScopedRequest<Object> {
        let objectType = objectType
        return resolveRequest { wire throws(RuntimeContractError) in
            try RuntimeContractWire.discoverPayload(objectType: objectType, wire: wire)
        }
    }

    /// Makes a Discover request for one object by its identifier.
    ///
    /// The request carries the `objectId` alone, as CoatyJS requires. A reply
    /// must still be an object of ``objectType``. The request does not name that
    /// type, so a provider with several typed Discover responders asks them one
    /// after another.
    ///
    /// - Parameter objectID: The object's identifier.
    /// - Returns: The request.
    public func discovery(objectID: UUID16) -> RuntimeScopedRequest<Object> {
        resolveRequest { wire throws(RuntimeContractError) in
            try RuntimeContractWire.discoverPayload(objectID: objectID, wire: wire)
        }
    }

    /// Makes a Query request for objects of ``objectType``.
    ///
    /// Each Retrieve reply carries an array of objects. One object of another
    /// `objectType`, or one the codec refuses, makes the whole reply
    /// ``RuntimeTypedEventFailure/undecodable(reason:)``. Object filters and
    /// join conditions need a raw request.
    ///
    /// A `coaty/3` Retrieve holds at most 512 objects. A longer one is
    /// ``RuntimeTypedEventFailure/undecodable(reason:)``.
    ///
    /// A Retrieve with no objects or an empty array, whose `privateData` has an
    /// integer `code` and a string `message`, is
    /// ``RuntimeTypedEventFailure/remote(code:message:)``.
    ///
    /// - Returns: The request.
    public func query() -> RuntimeScopedRequest<[Object]> {
        let codec = object
        let objectType = objectType
        return RuntimeScopedRequest(
            capability: .query,
            operationName: nil,
            encode: RuntimeContractWire.requestEncoder { wire throws(RuntimeContractError) in
                try RuntimeContractWire.queryPayload(objectType: objectType, wire: wire)
            },
            decode: { payload, wire in
                if let failure = RuntimeContractWire.replyError(payload, members: ["objects", "object"], wire: wire) {
                    return .failure(failure)
                }
                return RuntimeContractWire.retrievedObjects(payload, using: codec, objectType: objectType, wire: wire)
            }
        )
    }

    /// Makes an Update request that proposes a new state of one object.
    ///
    /// The object is checked as for ``advertisement(_:)``. An object that fails
    /// makes the request throw ``RuntimeRequestError/notEncodable(reason:)``.
    /// The value of a Complete reply is `nil` when it carries no object and no
    /// error.
    ///
    /// A Complete with no object or an empty one is
    /// ``RuntimeTypedEventFailure/remote(code:message:)`` when it has an `error`
    /// member, or `privateData` with an integer `code` and a string `message`.
    ///
    /// A type that is not the core type's own is published on two routes, which
    /// the runtime tracks as one request. A provider that receives both may
    /// answer twice, so identify replies by source.
    ///
    /// - Parameter object: The proposed object.
    /// - Returns: The request.
    public func update(_ object: Object) -> RuntimeScopedRequest<Object?> {
        let codec = self.object
        let objectType = objectType
        return RuntimeScopedRequest(
            capability: .update,
            operationName: nil,
            encode: RuntimeContractWire.requestEncoder { wire throws(RuntimeContractError) in
                try RuntimeContractWire.updatePayload(object, using: codec, objectType: objectType, wire: wire)
            },
            decode: { payload, wire in
                if let failure = RuntimeContractWire.replyError(
                    payload, members: ["object"], readsErrorMember: true, wire: wire
                ) {
                    return .failure(failure)
                }
                return RuntimeContractWire.completedObject(payload, using: codec, objectType: objectType, wire: wire)
            }
        )
    }

    private func resolveRequest(
        _ payload: @escaping @Sendable (WireCodec) throws(RuntimeContractError) -> [UInt8]
    ) -> RuntimeScopedRequest<Object> {
        let codec = object
        let objectType = objectType
        return RuntimeScopedRequest(
            capability: .discover,
            operationName: nil,
            encode: RuntimeContractWire.requestEncoder(payload),
            decode: { reply, wire in
                if let failure = RuntimeContractWire.replyError(reply, members: ["object"], wire: wire) {
                    return .failure(failure)
                }
                return RuntimeContractWire.eventObject(reply, using: codec, objectType: objectType, wire: wire)
            }
        )
    }
}

extension RuntimeContractWire {
    /// Adapts an envelope builder to a scoped request.
    static func requestEncoder(
        _ payload: @escaping @Sendable (WireCodec) throws(RuntimeContractError) -> [UInt8]
    ) -> @Sendable (WireCodec) throws(RuntimeRequestError) -> [UInt8] {
        { (wire: WireCodec) throws(RuntimeRequestError) -> [UInt8] in
            do throws(RuntimeContractError) {
                return try payload(wire)
            } catch {
                switch error {
                case .notEncodable(let reason), .undecodable(let reason):
                    throw .notEncodable(reason: reason)
                }
            }
        }
    }
}

// MARK: - Object request payloads and typed decoding

extension RuntimeContractWire {
    // MARK: - Object requests

    static func updatePayload<Value>(
        _ value: Value, using codec: RuntimeValueCodec<Value>, objectType: String, wire: WireCodec
    ) throws(RuntimeContractError) -> [UInt8] {
        let object = try contractObject(value, using: codec, objectType: objectType, wire: wire)
        return try envelope(wire) { .update(try OwnedUpdateWireData(codec: wire, object: object)) }
    }

    static func discoverPayload(objectType: String, wire: WireCodec) throws(RuntimeContractError) -> [UInt8] {
        let types = try stringArray(objectType, wire: wire)
        return try envelope(wire) {
            .discover(try OwnedDiscoverWireData(
                codec: wire, externalId: nil, objectId: nil, objectTypes: types, coreTypes: nil
            ))
        }
    }

    /// `objectId` is a text string in both profiles, never a tagged CBOR UUID.
    static func discoverPayload(objectID: UUID16, wire: WireCodec) throws(RuntimeContractError) -> [UInt8] {
        let text = UUID(uuid: objectID.bytes).uuidString.lowercased()
        return try envelope(wire) {
            .discover(try OwnedDiscoverWireData(
                codec: wire, externalId: nil, objectId: Array(text.utf8), objectTypes: nil, coreTypes: nil
            ))
        }
    }

    static func queryPayload(objectType: String, wire: WireCodec) throws(RuntimeContractError) -> [UInt8] {
        let types = try stringArray(objectType, wire: wire)
        return try envelope(wire) {
            .query(try OwnedQueryWireData(
                codec: wire, objectTypes: types, coreTypes: nil, objectFilter: nil, objectJoinConditions: nil
            ))
        }
    }

    private static func stringArray(_ value: String, wire: WireCodec) throws(RuntimeContractError) -> [UInt8] {
        // The JSON writer reads a backslash as the start of an escape.
        let content = wire.profile == .coaty3JSON ? value.replacing("\\", with: "\\\\") : value
        return try encodeValue(content, using: RuntimeValueCodec<String>(
            encode: { content, writer in
                var content = content
                try content.withUTF8 { bytes in
                    try writer.beginArray()
                    try writer.writeEncodedStringValue(ByteSlice(bytes: bytes.baseAddress!, length: bytes.count))
                    try writer.endArray()
                }
            },
            decode: { _, _ in value }
        ), wire: wire)
    }

    /// Decodes the object of an Advertise or a Resolve.
    static func eventObject<Value>(
        _ payload: [UInt8], using codec: RuntimeValueCodec<Value>, objectType: String, wire: WireCodec
    ) -> Result<Value, RuntimeTypedEventFailure> {
        decodedEnvelope(payload, wire: wire) { reader, _ in
            guard let object = reader.readOptionalRaw("object") else {
                throw RuntimeContractError.undecodable(reason: "the event carries no object")
            }
            return try typedObject(object, using: codec, objectType: objectType, wire: wire)
        }
    }

    /// Decodes a Deadvertise. Identifiers that are not UUIDs are left out.
    static func departure(
        _ payload: [UInt8], wire: WireCodec
    ) -> Result<RuntimeDeparture, RuntimeTypedEventFailure> {
        decodedEnvelope(payload, wire: wire) { reader, _ in
            var objectIDs: [UUID16] = []
            try reader.readIdentifierElements("objectIds") { objectID in
                if let objectID { objectIDs.append(objectID) }
            }
            return RuntimeDeparture(objectIDs: objectIDs)
        }
    }

    /// Decodes the objects of a Retrieve. One refused object fails the reply.
    ///
    /// A single object, also under the legacy `object` member, is one element.
    static func retrievedObjects<Value>(
        _ payload: [UInt8], using codec: RuntimeValueCodec<Value>, objectType: String, wire: WireCodec
    ) -> Result<[Value], RuntimeTypedEventFailure> {
        decodedEnvelope(payload, wire: wire) { reader, _ in
            guard let objects = reader.readOptionalRaw("objects") ?? reader.readOptionalRaw("object") else {
                throw RuntimeContractError.undecodable(reason: "the Retrieve carries no objects")
            }
            return try elements(objects, wire: wire).map {
                try typedObject($0, using: codec, objectType: objectType, wire: wire)
            }
        }
    }

    /// Decodes a Complete. The value is `nil` when it carries no object.
    ///
    /// A payload with an `objectId` and no `object` is read as a bare object,
    /// which external producers send.
    static func completedObject<Value>(
        _ payload: [UInt8], using codec: RuntimeValueCodec<Value>, objectType: String, wire: WireCodec
    ) -> Result<Value?, RuntimeTypedEventFailure> {
        decodedEnvelope(payload, wire: wire) { reader, whole -> Value? in
            if let object = reader.readOptionalRaw("object") {
                return try typedObject(object, using: codec, objectType: objectType, wire: wire)
            }
            guard reader.readField("objectId") != nil else { return nil }
            return try typedObject(whole, using: codec, objectType: objectType, wire: wire)
        }
    }

    /// Decodes a Channel event that carries one object.
    ///
    /// A payload with an `objectId` and none of `object`, `objects` and
    /// `privateData` is read as a bare object, which external producers send.
    /// Private data is ignored when the contract has no codec for it.
    static func channelValue<Object, PrivateData>(
        _ payload: [UInt8], using codec: RuntimeValueCodec<Object>,
        privateData privateCodec: RuntimeValueCodec<PrivateData>?, wire: WireCodec
    ) -> Result<RuntimeChannelValue<Object, PrivateData>, RuntimeTypedEventFailure> {
        decodedEnvelope(payload, wire: wire) { reader, whole in
            let extra = reader.readOptionalRaw("privateData")
            let object: ByteSlice
            if let single = reader.readOptionalRaw("object") {
                object = single
            } else if reader.readOptionalRaw("objects") != nil {
                throw RuntimeContractError.undecodable(
                    reason: "the Channel event carries several objects, not one object"
                )
            } else if extra != nil {
                throw RuntimeContractError.undecodable(
                    reason: "the Channel event carries private data without an object"
                )
            } else if reader.readField("objectId") != nil {
                object = whole
            } else {
                throw RuntimeContractError.undecodable(reason: "the Channel event carries no object")
            }
            return RuntimeChannelValue(
                object: try codec.decodeValue(object, wire),
                privateData: try extra.flatMap { bytes in
                    try privateCodec.map { try $0.decodeValue(bytes, wire) }
                }
            )
        }
    }

    /// Runs one decoder over the event. Every thrown error is an undecodable event.
    private static func decodedEnvelope<Value>(
        _ payload: [UInt8], wire: WireCodec, _ body: (WireReader, ByteSlice) throws -> Value
    ) -> Result<Value, RuntimeTypedEventFailure> {
        do throws(RuntimeContractError) {
            return .success(try withEnvelope(payload, wire: wire, body))
        } catch {
            switch error {
            case .undecodable(let reason), .notEncodable(let reason):
                return .failure(.undecodable(reason: reason))
            }
        }
    }

    /// Checks the object's type before its codec reads it.
    private static func typedObject<Value>(
        _ object: ByteSlice, using codec: RuntimeValueCodec<Value>, objectType: String, wire: WireCodec
    ) throws -> Value {
        // The reader cannot index a longer object, so it has no type to compare.
        try requireFieldLimit(object, wire: wire)
        let matches = object.withBytes { pointer, count in
            let reader = wire.reader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: count)
            return (try? reader.validate()) != nil && isObjectType(objectType, reader: reader, wire: wire)
        }
        guard matches else { throw RuntimeContractError.undecodable(reason: otherObjectTypeReason) }
        return try codec.decodeValue(object, wire)
    }

    /// The elements of an array, or the value itself when it is not one.
    /// The slices borrow from `value`.
    private static func elements(_ value: ByteSlice, wire: WireCodec) throws -> [ByteSlice] {
        var result: [ByteSlice] = []
        switch wire.profile {
        case .coaty3JSON:
            guard value.byte(at: 0) == UInt8(ascii: "[") else { return [value] }
            try WireValueReader(value, maximumPayloadBytes: wire.maximumPayloadBytes)
                .withArrayElements { result.append($0) }
        case .axoloty1CBOR:
            guard let first = value.byte(at: 0), first >> 5 == 4 else { return [value] }
            let walked: Result<Void, any Error> = value.withBytes { pointer, count in
                Result {
                    let base = pointer.assumingMemoryBound(to: UInt8.self)
                    var reader = CBORReader(bytes: base, length: count, maximumStringLength: wire.maximumPayloadBytes)
                    for _ in 0..<(try reader.readArrayHeader()) {
                        let start = count - reader.remaining
                        try reader.skipItem()
                        result.append(ByteSlice(bytes: base + start, length: count - reader.remaining - start))
                    }
                }
            }
            try walked.get()
        }
        return result
    }
}
