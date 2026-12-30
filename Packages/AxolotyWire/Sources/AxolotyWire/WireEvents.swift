// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// swiftlint:disable cyclomatic_complexity
/// The complete set of Coaty event payloads accepted by the wire codec.
///
/// Values in this enum borrow the reader's input buffer and are consequently
/// synchronous values. Use ``owned()`` before crossing an asynchronous
/// boundary; it validates and copies every raw field before returning.
public enum BorrowedWireEvent {
    case advertise(AdvertiseWireData)
    case deadvertise(DeadvertiseWireData)
    case channel(ChannelWireData)
    case associate(AssociateWireData)
    case ioValue(IoValueWireData)
    case discover(DiscoverWireData)
    case resolve(ResolveWireData)
    case query(QueryWireData)
    case retrieve(RetrieveWireData)
    case update(UpdateWireData)
    case complete(CompleteWireData)
    case call(CallWireData)
    case returnEvent(ReturnWireData)

    /// Decodes and selects an event directly from a validated borrowed message.
    ///
    /// The reader's engine follows the message's route profile, so this is
    /// available in every build. In a build without `_JSONCore`, only an
    /// `axoloty/1` route can decode. A JSON route throws
    /// `WireDecodeError(.invalidValue)`; a raw or unrecognized route throws
    /// `WireDecodeError(.malformedTopic)`.
    public init(message: BorrowedMessage) throws(WireDecodeError) {
        guard let eventType = message.eventType else {
            throw WireDecodeError(.malformedTopic)
        }
        self = try Self(eventType: eventType, from: message.reader())
    }

    /// Encodes the selected event through the centralized wire dispatch.
    public func encode(to writer: inout WireWriter) throws(WireEncodeError) {
        switch self {
        case .advertise(let value): try value.encode(to: &writer)
        case .deadvertise(let value): try value.encode(to: &writer)
        case .channel(let value): try value.encode(to: &writer)
        case .associate(let value): try value.encode(to: &writer)
        case .ioValue(let value): try value.encode(to: &writer)
        case .discover(let value): try value.encode(to: &writer)
        case .resolve(let value): try value.encode(to: &writer)
        case .query(let value): try value.encode(to: &writer)
        case .retrieve(let value): try value.encode(to: &writer)
        case .update(let value): try value.encode(to: &writer)
        case .complete(let value): try value.encode(to: &writer)
        case .call(let value): try value.encode(to: &writer)
        case .returnEvent(let value): try value.encode(to: &writer)
        }
    }

    /// Copies every borrowed field into an owned `coaty/3` event after validating raw JSON.
    ///
    /// - Throws: ``WireDecodeError`` if a raw field is malformed or has the
    ///   semantic shape required by its event field.
    public func owned() throws(WireDecodeError) -> OwnedWireEvent {
        try owned(profile: .coaty3JSON)
    }

    /// Copies every borrowed field into an owned event tagged with `profile`.
    ///
    /// The raw field bytes retain their exact encoding. A field that is not a
    /// legal value of `profile` is rejected rather than transcoded, so a
    /// `coaty/3` JSON field cannot silently enter an `axoloty/1` CBOR event
    /// (or the reverse).
    ///
    /// - Parameter profile: The profile whose encoding the borrowed fields
    ///   carry.
    /// - Throws: ``WireDecodeError`` if a raw field is malformed, has the
    ///   wrong shape, or is not a legal value of `profile`.
    public func owned(profile: WireProfile) throws(WireDecodeError) -> OwnedWireEvent {
        try owned(codec: WireCodec(profile: profile))
    }

    /// Copies and validates raw fields under a configured frame bound.
    ///
    /// - Parameter codec: Codec used to read the complete event.
    /// - Returns: An independent owned event in the same encoding.
    /// - Throws: ``WireDecodeError`` for malformed or oversized fields.
    func owned(codec: WireCodec) throws(WireDecodeError) -> OwnedWireEvent {
        func copy(_ value: ByteSlice) throws(WireDecodeError) -> [UInt8] {
            guard value.length <= codec.maximumPayloadBytes else {
                throw WireDecodeError(.payloadExceedsLimit, byteOffset: value.length)
            }
            return value.ownedBytes()
        }
        func optional(_ value: ByteSlice?) throws(WireDecodeError) -> [UInt8]? {
            guard let value else { return nil }
            return try copy(value)
        }
        switch self {
        case .advertise(let x): return .advertise(try OwnedAdvertiseWireData(
            codec: codec,
            object: copy(x.object),
            privateData: optional(x.privateData),
            leaseMS: x.leaseMS,
            ownerEpoch: x.ownerEpoch
        ))
        case .deadvertise(let x): return .deadvertise(try OwnedDeadvertiseWireData(codec: codec, objectIds: copy(x.objectIds)))
        case .channel(let x): return .channel(try OwnedChannelWireData(codec: codec, object: optional(x.object), objects: optional(x.objects), privateData: optional(x.privateData)))
        case .associate(let x):
            return .associate(try OwnedAssociateWireData(
                codec: codec, ioSourceId: x.ioSourceId, ioActorId: x.ioActorId,
                associatingRoute: optional(x.associatingRoute), isExternalRoute: x.isExternalRoute,
                rate: x.updateRateMS.map(Int64.init) ?? x.updateRate.map(Int64.init)
            ))
        case .ioValue(let x): return .ioValue(try OwnedIoValueWireData(codec: codec, payload: copy(x.payload)))
        case .discover(let x): return .discover(try OwnedDiscoverWireData(codec: codec, externalId: optional(x.externalId), objectId: optional(x.objectId), objectTypes: optional(x.objectTypes), coreTypes: optional(x.coreTypes)))
        case .resolve(let x): return .resolve(try OwnedResolveWireData(codec: codec, object: copy(x.object), relatedObjects: optional(x.relatedObjects), privateData: optional(x.privateData)))
        case .query(let x): return .query(try OwnedQueryWireData(codec: codec, objectTypes: optional(x.objectTypes), coreTypes: optional(x.coreTypes), objectFilter: optional(x.objectFilter), objectJoinConditions: optional(x.objectJoinConditions)))
        case .retrieve(let x): return .retrieve(try OwnedRetrieveWireData(codec: codec, objects: copy(x.objects), privateData: optional(x.privateData)))
        case .update(let x): return .update(try OwnedUpdateWireData(codec: codec, object: copy(x.object)))
        case .complete(let x): return .complete(try OwnedCompleteWireData(codec: codec, object: optional(x.object), privateData: optional(x.privateData)))
        case .call(let x): return .call(try OwnedCallWireData(codec: codec, parameters: optional(x.parameters), filter: optional(x.filter)))
        case .returnEvent(let x): return .returnEvent(try OwnedReturnWireData(codec: codec, result: optional(x.result), executionInfo: optional(x.executionInfo), error: optional(x.error)))
        }
    }

    /// Decodes the payload selected by `eventType`.
    public init(eventType: WireEventType, from reader: WireReader) throws(WireDecodeError) {
        switch eventType {
        case .advertise: self = .advertise(try AdvertiseWireData(from: reader))
        case .deadvertise: self = .deadvertise(try DeadvertiseWireData(from: reader))
        case .channel: self = .channel(try ChannelWireData(from: reader))
        case .associate: self = .associate(try AssociateWireData(from: reader))
        case .ioValue: self = .ioValue(try IoValueWireData(from: reader))
        case .discover: self = .discover(try DiscoverWireData(from: reader))
        case .resolve: self = .resolve(try ResolveWireData(from: reader))
        case .query: self = .query(try QueryWireData(from: reader))
        case .retrieve: self = .retrieve(try RetrieveWireData(from: reader))
        case .update: self = .update(try UpdateWireData(from: reader))
        case .complete: self = .complete(try CompleteWireData(from: reader))
        case .call: self = .call(try CallWireData(from: reader))
        case .returnEvent: self = .returnEvent(try ReturnWireData(from: reader))
        }
    }
}

/// An exhaustive owned event value suitable for asynchronous delivery.
/// Each associated value owns independent copies of every borrowed field.
public enum OwnedWireEvent: Sendable, Equatable {
    case advertise(OwnedAdvertiseWireData), deadvertise(OwnedDeadvertiseWireData), channel(OwnedChannelWireData), associate(OwnedAssociateWireData), ioValue(OwnedIoValueWireData), discover(OwnedDiscoverWireData), resolve(OwnedResolveWireData), query(OwnedQueryWireData), retrieve(OwnedRetrieveWireData), update(OwnedUpdateWireData), complete(OwnedCompleteWireData), call(OwnedCallWireData), returnEvent(OwnedReturnWireData)

    /// The wire profile whose encoding every owned field carries.
    public var profile: WireProfile {
        switch self {
        case .advertise(let x): return x.profile
        case .deadvertise(let x): return x.profile
        case .channel(let x): return x.profile
        case .associate(let x): return x.profile
        case .ioValue(let x): return x.profile
        case .discover(let x): return x.profile
        case .resolve(let x): return x.profile
        case .query(let x): return x.profile
        case .retrieve(let x): return x.profile
        case .update(let x): return x.profile
        case .complete(let x): return x.profile
        case .call(let x): return x.profile
        case .returnEvent(let x): return x.profile
        }
    }

    /// Encodes every owned event through the fixed-buffer wire writer.
    ///
    /// - Parameter writer: The destination writer. Its profile must match
    ///   ``profile``.
    /// - Throws: ``WireEncodeError`` with ``WireEncodeError/profileMismatch``
    ///   when `writer` emits a different profile, because re-encoding raw
    ///   field bytes under another profile would transcode or corrupt them.
    ///   ``WireEncodeError/bufferOverflow`` is thrown when the encoding does
    ///   not fit.
    public func encode(to writer: inout WireWriter) throws(WireEncodeError) {
        guard writer.profile == profile else { throw WireEncodeError.profileMismatch }
        switch self {
        case .advertise(let x):
            try writer.beginObject()
            try ownedRaw(&writer, "object", x.object)
            if writer.profile == .axoloty1CBOR {
                if let leaseMS = x.leaseMS {
                    try writer.writeComma()
                    try writer.writeIntField("leaseMs", leaseMS)
                }
                if let ownerEpoch = x.ownerEpoch {
                    try writer.writeComma()
                    try writer.writeIntField("ownerEpoch", ownerEpoch)
                }
            }
            if let value = x.privateData {
                try writer.writeComma()
                try ownedRaw(&writer, "privateData", value)
            }
            try writer.endObject()
        case .deadvertise(let x):
            try writer.beginObject(); try ownedRaw(&writer, "objectIds", x.objectIds); try writer.endObject()
        case .channel(let x):
            try writer.beginObject(); var first = true
            if let value = x.object { try ownedComma(&writer, &first); try ownedRaw(&writer, "object", value) }
            if let value = x.objects { try ownedComma(&writer, &first); try ownedRaw(&writer, "objects", value) }
            if let value = x.privateData { try ownedComma(&writer, &first); try ownedRaw(&writer, "privateData", value) }; try writer.endObject()
        case .associate(let x):
            try writer.beginObject(); try writer.writeUUIDField("ioSourceId", x.ioSourceId); try writer.writeComma(); try writer.writeUUIDField("ioActorId", x.ioActorId)
            if let value = x.associatingRoute { try writer.writeComma(); try ownedString(&writer, "associatingRoute", value) }
            if let value = x.isExternalRoute, value { try writer.writeComma(); try writer.writeBoolField("isExternalRoute", true) }
            try writer.writeAssociateRate(x.updateRateMS, native: x.updateRate)
            try writer.endObject()
        case .ioValue(let x): try writer.beginObject(); try ownedRaw(&writer, "payload", x.payload); try writer.endObject()
        case .discover(let x):
            try writer.beginObject(); var first = true
            if let value = x.externalId { try ownedComma(&writer, &first); try ownedString(&writer, "externalId", value) }; if let value = x.objectId { try ownedComma(&writer, &first); try ownedString(&writer, "objectId", value) }; if let value = x.objectTypes { try ownedComma(&writer, &first); try ownedRaw(&writer, "objectTypes", value) }; if let value = x.coreTypes { try ownedComma(&writer, &first); try ownedRaw(&writer, "coreTypes", value) }; try writer.endObject()
        case .resolve(let x): try writer.beginObject(); try ownedRaw(&writer, "object", x.object); if let value = x.relatedObjects { try writer.writeComma(); try ownedRaw(&writer, "relatedObjects", value) }; if let value = x.privateData { try writer.writeComma(); try ownedRaw(&writer, "privateData", value) }; try writer.endObject()
        case .query(let x): try writer.beginObject(); var first = true; if let value = x.objectTypes { try ownedComma(&writer, &first); try ownedRaw(&writer, "objectTypes", value) }; if let value = x.coreTypes { try ownedComma(&writer, &first); try ownedRaw(&writer, "coreTypes", value) }; if let value = x.objectFilter { try ownedComma(&writer, &first); try ownedRaw(&writer, "objectFilter", value) }; if let value = x.objectJoinConditions { try ownedComma(&writer, &first); try ownedRaw(&writer, "objectJoinConditions", value) }; try writer.endObject()
        case .retrieve(let x): try writer.beginObject(); try ownedRaw(&writer, "objects", x.objects); if let value = x.privateData { try writer.writeComma(); try ownedRaw(&writer, "privateData", value) }; try writer.endObject()
        case .update(let x): try writer.beginObject(); try ownedRaw(&writer, "object", x.object); try writer.endObject()
        case .complete(let x): try writer.beginObject(); var first = true; if let value = x.object { try ownedComma(&writer, &first); try ownedRaw(&writer, "object", value) }; if let value = x.privateData { try ownedComma(&writer, &first); try ownedRaw(&writer, "privateData", value) }; try writer.endObject()
        case .call(let x): try writer.beginObject(); var first = true; if let value = x.parameters { try ownedComma(&writer, &first); try ownedRaw(&writer, "parameters", value) }; if let value = x.filter { try ownedComma(&writer, &first); try ownedRaw(&writer, "filter", value) }; try writer.endObject()
        case .returnEvent(let x): try writer.beginObject(); var first = true; if let value = x.result { try ownedComma(&writer, &first); try ownedRaw(&writer, "result", value) }; if let value = x.executionInfo { try ownedComma(&writer, &first); try ownedRaw(&writer, "executionInfo", value) }; if let value = x.error { try ownedComma(&writer, &first); try ownedRaw(&writer, "error", value) }; try writer.endObject()
        }
    }
}

private func ownedString(_ writer: inout WireWriter, _ key: StaticString, _ bytes: [UInt8]) throws(WireEncodeError) {
    try bytes.withUnsafeBufferPointer { (buffer) throws(WireEncodeError) in
        guard let address = buffer.baseAddress else { try writer.writeStringField(key, ByteSlice(pointer: UnsafeRawPointer(bitPattern: 1)!, length: 0)); return }
        try writer.writeEncodedStringField(key, ByteSlice(bytes: address, length: buffer.count))
    }
}

private func ownedRaw(_ writer: inout WireWriter, _ key: StaticString, _ bytes: [UInt8]) throws(WireEncodeError) {
    try bytes.withUnsafeBufferPointer { (buffer) throws(WireEncodeError) in
        guard let address = buffer.baseAddress else { throw WireEncodeError.invalidValue }
        try writer.writeTrustedRawField(key, ByteSlice(bytes: address, length: buffer.count))
    }
}

private func ownedComma(_ writer: inout WireWriter, _ first: inout Bool) throws(WireEncodeError) {
    if !first { try writer.writeComma() }; first = false
}

// swiftlint:enable cyclomatic_complexity
