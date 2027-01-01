// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyWire
import Foundation

/// Converts JSON event envelopes to the payload format of a transport.
///
/// An application that builds its envelopes as JSON can use one code path for
/// both wire formats. `coaty/3` sends the JSON itself. For `axoloty/1` the codec
/// writes the deterministic CBOR form of the same envelope.
///
/// ```swift
/// let codec = RuntimeEnvelopeCodec(profile: transport.wireProfile)
/// let payload = try codec.encode(Array(json), as: .advertise)
/// let receipt = await runtime.publish(.advertise(payload))
/// ```
///
/// Only the identifier fields of the event schema become CBOR UUIDs: `objectId`,
/// `parentObjectId` and `locationId` of the objects that an event carries, the
/// `objectIds` of a Deadvertise, and the IO identifiers of an Associate. Every
/// other string stays text, also when it looks like a UUID. This includes the
/// `objectId` of a Discover and objects inside `privateData`, `parameters` or
/// `result`.
///
/// A JSON number with an integral value between -2^63 and 2^64-1 becomes a CBOR
/// integer. Any other number becomes the nearest `Double`, so digits beyond its
/// precision are lost, and a number beyond its range is refused.
///
/// The codec does not check that an event has its required fields. The runtime
/// does that when you publish the payload.
public struct RuntimeEnvelopeCodec: Sendable, Equatable {
    /// The payload format that ``encode(_:as:)`` produces.
    public let profile: WireProfile
    /// The largest payload that ``encode(_:as:)`` returns, in bytes.
    public let maximumPayloadBytes: Int

    /// Creates a codec for one payload format.
    ///
    /// - Parameters:
    ///   - profile: The wire profile of the runtime's transport.
    ///   - maximumPayloadBytes: The largest payload, 2,048 bytes by default. Use
    ///     the payload limit of the runtime if it is larger.
    public init(profile: WireProfile, maximumPayloadBytes: Int = WireBufferConfig.maxPayloadSize) {
        self.profile = profile
        self.maximumPayloadBytes = maximumPayloadBytes
    }

    /// Encodes one JSON envelope.
    ///
    /// - Parameters:
    ///   - json: The complete envelope as UTF-8 JSON. It must be an object,
    ///     except for ``RuntimeEventFamily/ioValue``, which takes any JSON value.
    ///   - family: The event family, which decides the fields that are UUIDs.
    /// - Returns: The payload for the codec's profile. For `coaty/3` these are the
    ///   bytes of `json`.
    /// - Throws: ``AxolotyError/invalidArgument(argument:reason:)`` if `json` is
    ///   malformed, repeats a key, is nested too deeply or holds an invalid
    ///   identifier, or if the payload exceeds ``maximumPayloadBytes``.
    public func encode(_ json: [UInt8], as family: RuntimeEventFamily) throws(AxolotyError) -> [UInt8] {
        try encode(json, slot: .event(family), requiresObject: family != .ioValue)
    }

    /// Encodes one JSON object without an event envelope.
    ///
    /// ``AxolotyRuntime/advertise(objectID:object:leaseMS:)`` and
    /// ``AxolotyRuntime/replace(objectID:object:leaseMS:waitingAtMost:)`` take such
    /// an object.
    ///
    /// - Parameter json: The complete Coaty object as UTF-8 JSON.
    /// - Returns: The object for the codec's profile.
    /// - Throws: ``AxolotyError/invalidArgument(argument:reason:)``, as for
    ///   ``encode(_:as:)``.
    public func encodeObject(_ json: [UInt8]) throws(AxolotyError) -> [UInt8] {
        try encode(json, slot: .object, requiresObject: true)
    }

    private func encode(
        _ json: [UInt8], slot: EnvelopeSlot, requiresObject: Bool
    ) throws(AxolotyError) -> [UInt8] {
        do throws(EnvelopeFailure) {
            return try json.withUnsafeBufferPointer { buffer throws(EnvelopeFailure) in
                try encode(buffer, slot: slot, requiresObject: requiresObject)
            }
        } catch {
            throw .invalidArgument(argument: "json", reason: error.reason)
        }
    }

    private func encode(
        _ json: UnsafeBufferPointer<UInt8>, slot: EnvelopeSlot, requiresObject: Bool
    ) throws(EnvelopeFailure) -> [UInt8] {
        guard let base = json.baseAddress, json.count > 0 else { throw EnvelopeFailure("the JSON is empty") }
        let value = ByteSlice(bytes: base, length: json.count)
        if let failure = WireReader.nestedJSONValueFailure(value, maximumPayloadBytes: json.count) {
            throw EnvelopeFailure("invalid JSON: \(failure.reason) at byte \(failure.byteOffset)")
        }
        var parser = EnvelopeParser(json: json)
        let envelope = try parser.parse(slot)
        guard envelope.isObject || !requiresObject else { throw EnvelopeFailure("the JSON is not an object") }
        switch profile {
        case .coaty3JSON:
            guard json.count <= maximumPayloadBytes else { throw oversize }
            return Array(json)
        case .axoloty1CBOR:
            var bytes: [UInt8] = []
            // A CBOR item is rarely longer than its JSON text.
            bytes.reserveCapacity(min(json.count, max(0, maximumPayloadBytes)))
            envelope.append(to: &bytes)
            guard bytes.count <= maximumPayloadBytes else { throw oversize }
            return bytes
        }
    }

    private var oversize: EnvelopeFailure {
        EnvelopeFailure("the payload exceeds \(maximumPayloadBytes) bytes")
    }
}

private struct EnvelopeFailure: Error {
    let reason: String
    init(_ reason: String) { self.reason = reason }
}

/// The place of a value in the event schema.
private enum EnvelopeSlot: Equatable {
    case event(RuntimeEventFamily), object, objects, uuid, uuids, value

    /// The slot of a field of an object in this slot.
    func field(_ key: String) -> Self {
        switch (self, key) {
        case (.object, "objectId"), (.object, "parentObjectId"), (.object, "locationId"),
             (.event(.associate), "ioSourceId"), (.event(.associate), "ioActorId"):
            .uuid
        case (.event(.deadvertise), "objectIds"):
            .uuids
        case (.event(.advertise), "object"), (.event(.channel), "object"), (.event(.resolve), "object"),
             (.event(.update), "object"), (.event(.complete), "object"), (.event(.retrieve), "object"):
            .object
        case (.event(.channel), "objects"), (.event(.resolve), "relatedObjects"), (.event(.retrieve), "objects"):
            .objects
        default:
            .value
        }
    }

    /// The slot of an element of an array in this slot.
    var element: Self {
        switch self {
        case .objects: .object
        case .uuids: .uuid
        default: .value
        }
    }
}

/// One JSON value, as the CBOR item that it becomes.
private enum EnvelopeValue {
    case text([UInt8])
    case uuid(UUID16)
    case unsigned(UInt64)
    /// The integer -1 - argument.
    case negative(UInt64)
    case double(Double)
    case bool(Bool)
    case null
    case array([EnvelopeValue])
    case object([(key: [UInt8], value: EnvelopeValue)])

    var isObject: Bool {
        if case .object = self { return true }
        return false
    }

    /// Writes the deterministic encoding of RFC 8949, section 4.2.1.
    func append(to bytes: inout [UInt8]) {
        switch self {
        case .text(let text): Self.appendText(text, to: &bytes)
        case .uuid(let id):
            Self.appendItem(to: &bytes, maximumBytes: 19) { writer throws(WireEncodeError) in try writer.writeUUID(id) }
        case .unsigned(let value): Self.appendHead(major: 0, value, to: &bytes)
        case .negative(let argument): Self.appendHead(major: 1, argument, to: &bytes)
        case .double(let value):
            Self.appendItem(to: &bytes, maximumBytes: 9) { writer throws(WireEncodeError) in
                try writer.writeFloat64(value)
            }
        case .bool(let value): bytes.append(value ? 0xF5 : 0xF4)
        case .null: bytes.append(0xF6)
        case .array(let elements):
            Self.appendHead(major: 4, UInt64(elements.count), to: &bytes)
            for element in elements { element.append(to: &bytes) }
        case .object(let fields):
            Self.appendHead(major: 5, UInt64(fields.count), to: &bytes)
            // The head of a text key starts with its length, so shorter keys come first.
            let sorted = fields.sorted {
                $0.key.count == $1.key.count ? $0.key.lexicographicallyPrecedes($1.key) : $0.key.count < $1.key.count
            }
            for field in sorted {
                Self.appendText(field.key, to: &bytes)
                field.value.append(to: &bytes)
            }
        }
    }

    private static func appendText(_ text: [UInt8], to bytes: inout [UInt8]) {
        appendHead(major: 3, UInt64(text.count), to: &bytes)
        bytes.append(contentsOf: text)
    }

    private static func appendHead(major: UInt8, _ argument: UInt64, to bytes: inout [UInt8]) {
        appendItem(to: &bytes, maximumBytes: 9) { writer throws(WireEncodeError) in
            try writer.writeHead(major: major, argument: argument)
        }
    }

    /// Appends one item through the profile's own writer.
    private static func appendItem(
        to bytes: inout [UInt8], maximumBytes: Int, _ write: (inout CBORWriter) throws(WireEncodeError) -> Void
    ) {
        withUnsafeTemporaryAllocation(of: UInt8.self, capacity: maximumBytes) { buffer in
            guard let base = buffer.baseAddress else { return }
            var writer = CBORWriter(buffer: base, capacity: maximumBytes)
            do throws(WireEncodeError) {
                try write(&writer)
            } catch {
                preconditionFailure("unreachable: \(maximumBytes) bytes hold this item")
            }
            bytes.append(contentsOf: UnsafeBufferPointer(start: base, count: writer.position))
        }
    }
}

/// Reads JSON that the strict wire validator has accepted.
///
/// The validator has checked the syntax, the nesting depth and the keys of the
/// outermost object. This parser locates the values and refuses a repeated key
/// in every object, as `axoloty/1` requires for every map.
private struct EnvelopeParser {
    let json: UnsafeBufferPointer<UInt8>
    private var position = 0

    init(json: UnsafeBufferPointer<UInt8>) { self.json = json }

    mutating func parse(_ slot: EnvelopeSlot) throws(EnvelopeFailure) -> EnvelopeValue {
        switch try nextByte() {
        case UInt8(ascii: "{"):
            position += 1
            var fields: [(key: [UInt8], value: EnvelopeValue)] = []
            while try !takeEnd(UInt8(ascii: "}")) {
                let key = try string()
                guard !fields.contains(where: { $0.key == key }) else {
                    throw EnvelopeFailure("an object repeats the key \"\(String(decoding: key, as: UTF8.self))\"")
                }
                // The colon.
                _ = try nextByte()
                position += 1
                fields.append((key, try parse(slot.field(String(decoding: key, as: UTF8.self)))))
            }
            return .object(fields)
        case UInt8(ascii: "["):
            position += 1
            var elements: [EnvelopeValue] = []
            while try !takeEnd(UInt8(ascii: "]")) { elements.append(try parse(slot.element)) }
            return .array(elements)
        case UInt8(ascii: "\""):
            let text = try string()
            return slot == .uuid ? .uuid(try identifier(text)) : .text(text)
        case UInt8(ascii: "t"):
            position += 4
            return .bool(true)
        case UInt8(ascii: "f"):
            position += 5
            return .bool(false)
        case UInt8(ascii: "n"):
            position += 4
            return .null
        default:
            return try number()
        }
    }

    /// The next byte that is not whitespace.
    private mutating func nextByte() throws(EnvelopeFailure) -> UInt8 {
        while position < json.count {
            let byte = json[position]
            guard byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D else { return byte }
            position += 1
        }
        throw EnvelopeFailure("the JSON ends too early")
    }

    /// Passes a comma, or the end of a container.
    private mutating func takeEnd(_ end: UInt8) throws(EnvelopeFailure) -> Bool {
        var byte = try nextByte()
        if byte == UInt8(ascii: ",") {
            position += 1
            byte = try nextByte()
        }
        guard byte == end else { return false }
        position += 1
        return true
    }

    private mutating func string() throws(EnvelopeFailure) -> [UInt8] {
        // The opening quotation mark.
        _ = try nextByte()
        let start = position + 1
        var end = start
        var hasEscape = false
        while end < json.count, json[end] != UInt8(ascii: "\"") {
            if json[end] == UInt8(ascii: "\\") {
                hasEscape = true
                end += 1
            }
            end += 1
        }
        guard end < json.count else { throw EnvelopeFailure("the JSON ends too early") }
        position = end + 1
        guard hasEscape else { return Array(json[start..<end]) }
        do {
            let quoted = Data(UnsafeBufferPointer(rebasing: json[(start - 1)...end]))
            return Array(try JSONDecoder().decode(String.self, from: quoted).utf8)
        } catch {
            throw EnvelopeFailure("a string has an invalid escape at byte \(start)")
        }
    }

    private func identifier(_ text: [UInt8]) throws(EnvelopeFailure) -> UUID16 {
        let id = text.withUnsafeBufferPointer { buffer in
            buffer.baseAddress.flatMap { UUID16(parsing: ByteSlice(bytes: $0, length: buffer.count)) }
        }
        guard let id else { throw EnvelopeFailure("an identifier field does not hold a UUID") }
        return id
    }

    private mutating func number() throws(EnvelopeFailure) -> EnvelopeValue {
        let start = position
        var isInteger = true
        scan: while position < json.count {
            switch json[position] {
            case UInt8(ascii: "0")...UInt8(ascii: "9"), UInt8(ascii: "-"): break
            case UInt8(ascii: "."), UInt8(ascii: "e"), UInt8(ascii: "E"), UInt8(ascii: "+"): isInteger = false
            default: break scan
            }
            position += 1
        }
        let text = String(decoding: json[start..<position], as: UTF8.self)
        if isInteger {
            if let value = UInt64(text) { return .unsigned(value) }
            if let value = Int64(text) { return .integer(value) }
        }
        guard let value = Double(text), value.isFinite else {
            throw EnvelopeFailure("a number is out of range at byte \(start)")
        }
        // JSON does not tell 1.0 from 1, and a reader of an integer field refuses a float.
        if let integer = Int64(exactly: value) { return .integer(integer) }
        if let integer = UInt64(exactly: value) { return .unsigned(integer) }
        return .double(value)
    }
}

private extension EnvelopeValue {
    static func integer(_ value: Int64) -> Self {
        value < 0 ? .negative(UInt64(bitPattern: ~value)) : .unsigned(UInt64(value))
    }
}
