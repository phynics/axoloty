// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyWire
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

    private static let fieldLimitReason =
        "an object holds at most \(WireBufferConfig.maxIndexedFields) top-level fields"

    /// Refuses a value the wire reader cannot index because of its field count.
    static func requireFieldLimit(
        _ value: ByteSlice, wire: WireCodec
    ) throws(RuntimeContractError) {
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
        if overflows { throw .notEncodable(reason: fieldLimitReason) }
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
                throw .notEncodable(reason: fieldLimitReason)
            }
            // ErrorKit gives "\(error)" another meaning, which can be an empty text.
            throw .notEncodable(reason: "the value codec failed: \(String(describing: error))")
        }
        let length = writer.position
        guard writer.profile == wire.profile, length > 0, length <= capacity else {
            throw .notEncodable(reason: "the value codec did not write exactly one complete value")
        }
        let value = ByteSlice(bytes: buffer, length: length)
        guard !leftContainerOpen(writer), isOneValue(value, wire: wire) else {
            try requireFieldLimit(value, wire: wire)
            throw .notEncodable(reason: "the value codec did not write exactly one complete value")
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
        guard writer.profile == .axoloty1CBOR else { return false }
        var object = writer
        var array = writer
        return (try? object.endObject()) != nil || (try? array.endArray()) != nil
    }

    private static func isOneValue(_ bytes: ByteSlice, wire: WireCodec) -> Bool {
        switch wire.profile {
        case .coaty3JSON:
            return WireReader.isValidJSONValue(bytes, maximumPayloadBytes: wire.maximumPayloadBytes)
        case .axoloty1CBOR:
            return bytes.withBytes { pointer, count in
                var reader = CBORReader(
                    bytes: pointer.assumingMemoryBound(to: UInt8.self), length: count,
                    maximumStringLength: wire.maximumPayloadBytes
                )
                guard (try? reader.skipItem()) != nil else { return false }
                return reader.isAtEnd
            }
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
    static func contractObject<Value>(
        _ value: Value, using codec: RuntimeValueCodec<Value>, objectType: String, wire: WireCodec
    ) throws(RuntimeContractError) -> [UInt8] {
        let object = try encodeValue(value, using: codec, wire: wire)
        try requireCoatyObject(object, wire: wire)
        // The route follows the object, so a different type would leave the contract.
        try withEnvelope(object, wire: wire) { reader, _ in
            guard isObjectType(objectType, reader: reader, wire: wire) else {
                throw RuntimeContractError.notEncodable(reason: otherObjectTypeReason)
            }
        }
        return object
    }

    static let otherObjectTypeReason = "the object's objectType is not the contract's"

    static func isObjectType(_ objectType: String, reader: WireReader, wire: WireCodec) -> Bool {
        string("objectType", reader: reader, wire: wire)?.utf8.elementsEqual(objectType.utf8) ?? false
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
    private static func requireCoatyObject(
        _ object: [UInt8], wire: WireCodec
    ) throws(RuntimeContractError) {
        try withEnvelope(object, wire: wire) { reader, _ in
            func require(_ valid: Bool, _ field: String) throws {
                guard valid else {
                    throw RuntimeContractError.notEncodable(reason: "the object's \(field) is missing or invalid")
                }
            }
            func isText(_ key: StaticString) -> Bool {
                string(key, reader: reader, wire: wire).map { !$0.isEmpty } ?? false
            }
            try require(reader.readUUID("objectId") != nil, "objectId")
            try require(isText("objectType"), "objectType")
            try require(string("name", reader: reader, wire: wire) != nil, "name")
            try require(string("coreType", reader: reader, wire: wire).map(coreTypes.contains) ?? false, "coreType")
            // Optional fields may be absent, but not null or of another type.
            try require(reader.readField("externalId") == nil || isText("externalId"), "externalId")
            try require(
                reader.readField("parentObjectId") == nil || reader.readUUID("parentObjectId") != nil
                    || isText("parentObjectId"), "parentObjectId"
            )
            try require(
                reader.readField("locationId") == nil || reader.readUUID("locationId") != nil
                    || isText("locationId"), "locationId"
            )
            try require(
                reader.readField("isDeactivated") == nil || reader.readBool("isDeactivated") != nil,
                "isDeactivated"
            )
        }
    }

    /// The decoded text of a string field, or `nil` when it is not a string.
    static func string(_ key: StaticString, reader: WireReader, wire: WireCodec) -> String? {
        guard let content = reader.readString(key) else { return nil }
        switch wire.profile {
        case .axoloty1CBOR:
            return content.withBytes { pointer, count in
                String(bytes: UnsafeRawBufferPointer(start: pointer, count: count), encoding: .utf8)
            }
        case .coaty3JSON:
            // The quoted value carries the escapes a JSON decoder resolves.
            guard let quoted = reader.readField(key) else { return nil }
            let data = quoted.withBytes { Data(bytes: $0, count: $1) }
            return try? JSONDecoder().decode(String.self, from: data)
        }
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
