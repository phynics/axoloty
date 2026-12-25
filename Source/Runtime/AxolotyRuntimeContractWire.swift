// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) @_spi(AxolotyProtocol) import AxolotyWire
import Foundation

/// A value that a contract codec could not encode or decode.
enum RuntimeContractError: Error, Sendable {
    case notEncodable(reason: String)
    case undecodable(reason: String)
}

/// The zero-filled buffer that one encoding writes into.
///
/// A large buffer is an anonymous mapping, not `calloc`: glibc reuses a freed
/// large block and then clears all of it on every call, about 0.5 ms for 8 MiB.
/// A mapping needs no clear and costs only the pages that the codec writes.
/// Both are zero-filled, so a byte that the codec did not write holds no old
/// data. A codec can replace its writer, and the runtime then reads such bytes.
private struct EncodingBuffer {
    /// Up to this size, clearing costs less than a mapping.
    private static let largestAllocatedBytes = 64 * 1024

    let bytes: UnsafeMutablePointer<UInt8>
    private let capacity: Int

    init?(capacity: Int) {
        guard capacity > 0 else { return nil }
        let storage: UnsafeMutableRawPointer?
        if capacity <= Self.largestAllocatedBytes {
            storage = calloc(capacity, 1)
        } else {
            let mapping = mmap(nil, capacity, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANON, -1, 0)
            storage = mapping == MAP_FAILED ? nil : mapping
        }
        guard let storage else { return nil }
        bytes = storage.assumingMemoryBound(to: UInt8.self)
        self.capacity = capacity
    }

    /// Gives the buffer back. Call it exactly once.
    func release() {
        if capacity <= Self.largestAllocatedBytes {
            free(bytes)
        } else {
            munmap(bytes, capacity)
        }
    }
}

/// Runs contract codecs and builds the event envelopes around their values.
///
/// The envelopes are the ones `AxolotyWire` encodes for every other host
/// publication. Everything here is synchronous and runs on the calling task.
enum RuntimeContractWire {
    /// The largest Return that carries a remote error, as for raw handlers.
    static let maximumRemoteErrorBytes = 1_024

    /// The most top-level fields of a typed object on `coaty/3`.
    static let maximumJSONFields = 256

    /// The most top-level fields of a typed object. See ADR 0023.
    static func fieldLimit(_ profile: WireProfile) -> Int {
        profile == .coaty3JSON ? maximumJSONFields : WireBufferConfig.maxIndexedFields
    }

    private static func fieldLimitReason(_ limit: Int) -> String {
        "an object holds at most \(limit) top-level fields"
    }

    /// Refuses an object with more fields than its profile allows.
    ///
    /// It checks nothing else, so a malformed value can pass.
    ///
    /// - Parameter isIndexed: Whether a ``WireReader`` reads the fields. Its
    ///   index holds 24 on every profile.
    static func requireFieldLimit(
        _ value: ByteSlice, wire: WireCodec, isIndexed: Bool = false
    ) throws(RuntimeContractError) {
        let limit = isIndexed ? WireBufferConfig.maxIndexedFields : fieldLimit(wire.profile)
        if wire.profile == .coaty3JSON {
            guard WireReader.jsonFieldCount(value) <= limit else {
                throw .notEncodable(reason: fieldLimitReason(limit))
            }
            return
        }
        let overflows = value.withBytes { pointer, count in
            let reader = wire.reader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: count)
            do throws(WireDecodeError) {
                try reader.validate()
                return false
            } catch {
                if case .fieldIndexOverflow = error.reason { return true }
                return false
            }
        }
        if overflows { throw .notEncodable(reason: fieldLimitReason(limit)) }
    }

    /// Encodes one value and checks that the codec wrote exactly one.
    static func encodeValue<Value>(
        _ value: Value, using codec: RuntimeValueCodec<Value>, wire: WireCodec
    ) throws(RuntimeContractError) -> [UInt8] {
        let capacity = wire.maximumPayloadBytes
        guard let encoding = EncodingBuffer(capacity: capacity) else {
            throw .notEncodable(reason: "no encoding buffer")
        }
        defer { encoding.release() }
        let buffer = encoding.bytes
        var writer = wire.writer(buffer: buffer, capacity: capacity)
        do {
            try codec.encodeValue(value, &writer)
        } catch let error as RuntimeContractError {
            throw error
        } catch {
            if error as? WireEncodeError == .invalidValue, isObjectFull(writer) {
                throw .notEncodable(reason: fieldLimitReason(WireBufferConfig.maxIndexedFields))
            }
            // ErrorKit gives "\(error)" another meaning, which can be an empty text.
            throw .notEncodable(reason: "the value codec failed: \(String(describing: error))")
        }
        let length = writer.position
        guard writer.profile == wire.profile, length > 0, length <= capacity else {
            throw .notEncodable(reason: "the value codec did not write exactly one complete value")
        }
        let value = ByteSlice(bytes: buffer, length: length)
        let incomplete = "the value codec did not write exactly one complete value"
        switch wire.profile {
        case .coaty3JSON:
            if let failure = WireReader.nestedJSONValueFailure(value, maximumPayloadBytes: capacity) {
                // A large object with very many keys exceeds the work of the key check.
                if case .payloadExceedsLimit = failure.reason { try requireFieldLimit(value, wire: wire) }
                throw .notEncodable(reason: incomplete)
            }
            try requireFieldLimit(value, wire: wire, isIndexed: codec.isIndexed)
        case .axoloty1CBOR:
            guard !leftContainerOpen(writer), isOneCBORItem(value, wire: wire) else {
                try requireFieldLimit(value, wire: wire)
                throw .notEncodable(reason: incomplete)
            }
        }
        return Array(UnsafeBufferPointer(start: buffer, count: length))
    }

    /// Whether a CBOR map is open and takes no further field.
    private static func isObjectFull(_ writer: WireWriter) -> Bool {
        guard writer.profile == .axoloty1CBOR else { return false }
        var probe = writer
        guard (try? probe.writeKey("k")) == nil else { return false }
        return (try? probe.endObject()) != nil
    }

    /// An unclosed CBOR container looks complete when it is empty, also behind a tag.
    private static func leftContainerOpen(_ writer: WireWriter) -> Bool {
        var object = writer
        var array = writer
        return (try? object.endObject()) != nil || (try? array.endArray()) != nil
    }

    private static func isOneCBORItem(_ bytes: ByteSlice, wire: WireCodec) -> Bool {
        bytes.withBytes { pointer, count in
            var reader = CBORReader(
                bytes: pointer.assumingMemoryBound(to: UInt8.self), length: count,
                maximumStringLength: wire.maximumPayloadBytes
            )
            guard (try? reader.skipItem()) != nil else { return false }
            return reader.isAtEnd
        }
    }
}

// MARK: - Envelopes

extension RuntimeContractWire {
    /// An Advertise of `value`, which must carry the contract's `objectType`.
    static func advertisePayload<Value>(
        _ value: Value, using codec: RuntimeValueCodec<Value>, objectType: String, wire: WireCodec
    ) throws(RuntimeContractError) -> [UInt8] {
        let object = try contractObject(value, using: codec, objectType: objectType, wire: wire)
        return try envelope(wire) {
            .advertise(try OwnedAdvertiseWireData(codec: wire, object: object, privateData: nil))
        }
    }

    /// The Deadvertise that the runtime also sends for its own objects.
    static func deadvertisePayload(objectID: UUID16, wire: WireCodec) throws(RuntimeContractError) -> [UInt8] {
        do {
            return try RuntimeWirePayload.deadvertise(uuid: objectID, profile: wire.profile)
        } catch {
            throw .notEncodable(reason: "the Deadvertise could not be encoded: \(String(describing: error))")
        }
    }

    /// Encodes a Coaty object that must carry the contract's `objectType`.
    ///
    /// - Parameter objectID: The identifier that the object must have, if any.
    static func contractObject<Value>(
        _ value: Value, using codec: RuntimeValueCodec<Value>, objectType: String,
        objectID: UUID16? = nil, wire: WireCodec
    ) throws(RuntimeContractError) -> [UInt8] {
        let object = try encodeValue(value, using: codec, wire: wire)
        let identity = try requireCoatyObject(object, wire: wire)
        // The route follows the object, so a different type would leave the contract.
        guard isObjectType(objectType, identity.objectType) else {
            throw .notEncodable(reason: otherObjectTypeReason)
        }
        guard objectID == nil || objectID == identity.objectID else {
            throw .notEncodable(reason: "the object's objectId is not the requested one")
        }
        return object
    }

    static let otherObjectTypeReason = "the object's objectType is not the contract's"

    /// Compares bytes, because Swift compares strings by canonical equivalence.
    static func isObjectType(_ objectType: String, _ received: String?) -> Bool {
        received?.utf8.elementsEqual(objectType.utf8) ?? false
    }

    /// A Channel event with one object and optional private data.
    static func channelPayload<Object, PrivateData>(
        _ object: Object, using codec: RuntimeValueCodec<Object>,
        privateData: PrivateData?, using privateCodec: RuntimeValueCodec<PrivateData>?,
        wire: WireCodec
    ) throws(RuntimeContractError) -> [UInt8] {
        let encoded = try encodeValue(object, using: codec, wire: wire)
        try requireCoatyObject(encoded, wire: wire)
        var extra: [UInt8]?
        if let privateData, let privateCodec {
            extra = try encodeValue(privateData, using: privateCodec, wire: wire)
        }
        return try envelope(wire) {
            .channel(try OwnedChannelWireData(codec: wire, object: encoded, objects: nil, privateData: extra))
        }
    }

    static func callPayload<Value>(
        _ value: Value, using codec: RuntimeValueCodec<Value>, wire: WireCodec
    ) throws(RuntimeContractError) -> [UInt8] {
        let parameters = try encodeValue(value, using: codec, wire: wire)
        return try envelope(wire) {
            .call(try OwnedCallWireData(codec: wire, parameters: parameters, filter: nil))
        }
    }

    static func returnPayload<Value>(
        _ value: Value, using codec: RuntimeValueCodec<Value>, wire: WireCodec
    ) throws(RuntimeContractError) -> [UInt8] {
        let result = try encodeValue(value, using: codec, wire: wire)
        return try envelope(wire) {
            .returnEvent(try OwnedReturnWireData(codec: wire, result: result, executionInfo: nil, error: nil))
        }
    }

    // MARK: - Object validation

    private static let coreTypes: Set<String> = [
        "CoatyObject", "User", "Annotation", "Task", "IoContext", "IoNode",
        "IoSource", "IoActor", "Identity", "Log", "Location", "Snapshot",
    ]

    /// Applies CoatyJS `CoreTypes.isObject` to the fields every core type shares.
    ///
    /// Identifiers must also be UUIDs where the runtime requires them: CBOR
    /// writes them tagged, so `ObjectEnvelope`, which reads JSON only, does not
    /// apply.
    ///
    /// - Returns: The object's `objectId` and `objectType`.
    @discardableResult
    private static func requireCoatyObject(
        _ object: [UInt8], wire: WireCodec
    ) throws(RuntimeContractError) -> (objectID: UUID16, objectType: String) {
        func invalid(_ field: String) -> RuntimeContractError {
            .notEncodable(reason: "the object's \(field) is missing or invalid")
        }
        // An object can have more fields than an index holds, so read them in one walk.
        return try withFields(
            [
                "objectId", "objectType", "name", "coreType",
                "externalId", "parentObjectId", "locationId", "isDeactivated",
            ],
            of: object, wire: wire
        ) { fields throws(RuntimeContractError) in
            func text(_ index: Int) -> String? { fields[index].flatMap { string($0, wire: wire) } }
            func isText(_ index: Int) -> Bool { text(index).map { !$0.isEmpty } ?? false }
            func isIdentifier(_ index: Int) -> Bool {
                fields[index].flatMap { uuid($0, wire: wire) } != nil || isText(index)
            }

            guard let objectID = fields[0].flatMap({ uuid($0, wire: wire) }) else { throw invalid("objectId") }
            guard let objectType = text(1), !objectType.isEmpty else { throw invalid("objectType") }
            guard text(2) != nil else { throw invalid("name") }
            guard text(3).map(coreTypes.contains) ?? false else { throw invalid("coreType") }
            // Optional fields may be absent, but not null or of another type.
            guard fields[4] == nil || isText(4) else { throw invalid("externalId") }
            guard fields[5] == nil || isIdentifier(5) else { throw invalid("parentObjectId") }
            guard fields[6] == nil || isIdentifier(6) else { throw invalid("locationId") }
            guard fields[7].map({ isBoolean($0, wire: wire) }) ?? true else { throw invalid("isDeactivated") }
            return (objectID, objectType)
        }
    }

    /// Lends the values of `keys` in one encoded object to `body`.
    private static func withFields<let count: Int, Output>(
        _ keys: InlineArray<count, StaticString>, of object: [UInt8], wire: WireCodec,
        _ body: (InlineArray<count, ByteSlice?>) throws(RuntimeContractError) -> Output
    ) throws(RuntimeContractError) -> Output {
        let result: Result<Output, RuntimeContractError> = object.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress,
                  let fields = wire.nestedObject(validating: ByteSlice(bytes: base, length: buffer.count))
            else { return .failure(.notEncodable(reason: "the value is not an object")) }
            do throws(RuntimeContractError) {
                return .success(try body(fields.readValues(keys)))
            } catch {
                return .failure(error)
            }
        }
        return try result.get()
    }

    /// The UUID in one encoded value.
    private static func uuid(_ value: ByteSlice, wire: WireCodec) -> UUID16? {
        value.withBytes { pointer, count in
            let bytes = pointer.assumingMemoryBound(to: UInt8.self)
            switch wire.profile {
            case .axoloty1CBOR:
                var reader = CBORReader(bytes: bytes, length: count, maximumStringLength: count)
                return try? reader.readUUID()
            case .coaty3JSON:
                guard count >= 2, bytes[0] == UInt8(ascii: "\"") else { return nil }
                return UUID16(parsing: ByteSlice(bytes: bytes + 1, length: count - 2))
            }
        }
    }

    private static func isBoolean(_ value: ByteSlice, wire: WireCodec) -> Bool {
        let first = value.byte(at: 0)
        switch wire.profile {
        case .axoloty1CBOR: return first == 0xF4 || first == 0xF5
        case .coaty3JSON: return first == UInt8(ascii: "t") || first == UInt8(ascii: "f")
        }
    }

    /// The decoded text of one encoded value, or `nil` when it is not a string.
    static func string(_ value: ByteSlice, wire: WireCodec) -> String? {
        value.withBytes { pointer, count -> String? in
            switch wire.profile {
            case .axoloty1CBOR:
                var reader = CBORReader(
                    bytes: pointer.assumingMemoryBound(to: UInt8.self), length: count, maximumStringLength: count
                )
                guard let content = try? reader.readTextString() else { return nil }
                return content.withBytes { String(bytes: UnsafeRawBufferPointer(start: $0, count: $1), encoding: .utf8) }
            case .coaty3JSON:
                let quoted = UnsafeRawBufferPointer(start: pointer, count: count)
                guard count >= 2, quoted[0] == UInt8(ascii: "\"") else { return nil }
                guard quoted.contains(UInt8(ascii: "\\")) else {
                    return String(bytes: quoted[1..<(count - 1)], encoding: .utf8)
                }
                // Only a JSON decoder resolves the escapes.
                return try? JSONDecoder().decode(String.self, from: Data(quoted))
            }
        }
    }

    /// The decoded text of a string field, or `nil` when it is not a string.
    static func string(_ key: StaticString, reader: WireReader, wire: WireCodec) -> String? {
        reader.readField(key).flatMap { string($0, wire: wire) }
    }

    static func envelope(
        _ wire: WireCodec, _ event: () throws -> OwnedWireEvent
    ) throws(RuntimeContractError) -> [UInt8] {
        do {
            return try event().encodedBytes(capacity: wire.maximumPayloadBytes)
        } catch {
            throw .notEncodable(reason: "the value does not fit its event: \(String(describing: error))")
        }
    }

    // MARK: - Decoding

    /// Decodes the parameters of a Call.
    ///
    /// A payload with neither `parameters` nor `filter` is read as a bare object
    /// of parameters, which external producers send.
    static func callParameters<Value>(
        _ payload: [UInt8], using codec: RuntimeValueCodec<Value>, wire: WireCodec
    ) throws(RuntimeContractError) -> Value {
        try withEnvelope(payload, wire: wire) { reader, whole in
            if let parameters = reader.readField("parameters") {
                return try codec.decodeValue(parameters, wire)
            }
            guard reader.readField("filter") == nil else {
                throw RuntimeContractError.undecodable(reason: "the Call carries no parameters")
            }
            return try codec.decodeValue(whole, wire)
        }
    }

    /// Decodes a Return.
    ///
    /// An `error` wins over a `result`. A `null` error counts as no error. A
    /// `null` result goes to the codec. A payload without any of the `error`,
    /// `result` and `executionInfo` fields is read as a bare object result,
    /// which external producers send.
    static func returnResult<Value>(
        _ payload: [UInt8], using codec: RuntimeValueCodec<Value>, wire: WireCodec
    ) -> Result<Value, RuntimeTypedEventFailure> {
        do throws(RuntimeContractError) {
            let outcome: Result<Value, RuntimeTypedEventFailure> = try withEnvelope(payload, wire: wire) { reader, whole in
                if let error = reader.readOptionalRaw("error") {
                    return .failure(remoteFailure(error, wire: wire))
                }
                if let result = reader.readField("result") {
                    return .success(try codec.decodeValue(result, wire))
                }
                guard reader.readField("error") == nil, reader.readField("executionInfo") == nil else {
                    throw RuntimeContractError.undecodable(reason: "the Return carries neither result nor error")
                }
                return .success(try codec.decodeValue(whole, wire))
            }
            return outcome
        } catch {
            switch error {
            case .undecodable(let reason), .notEncodable(let reason):
                return .failure(.undecodable(reason: reason))
            }
        }
    }

    /// Lends the top-level object reader, and the whole payload, to `body`.
    static func withEnvelope<Output>(
        _ payload: [UInt8], wire: WireCodec,
        _ body: (WireReader, ByteSlice) throws -> Output
    ) throws(RuntimeContractError) -> Output {
        let result: Result<Output, any Error> = payload.withUnsafeBufferPointer { buffer in
            Result {
                guard let base = buffer.baseAddress else {
                    throw RuntimeContractError.undecodable(reason: "the payload is empty")
                }
                let reader = wire.reader(bytes: base, length: buffer.count)
                try reader.validate()
                return try body(reader, ByteSlice(bytes: base, length: buffer.count))
            }
        }
        do {
            return try result.get()
        } catch let error as RuntimeContractError {
            throw error
        } catch {
            throw .undecodable(reason: String(describing: error))
        }
    }
}
