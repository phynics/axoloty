// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyWire
import Foundation

/// Encodes and decodes one complete value for a typed contract.
///
/// The transport selects the wire profile: `coaty/3` JSON or `axoloty/1` CBOR.
/// Both closures see that profile, through the writer and the codec, and may
/// behave differently per profile. They never run on the runtime's executor:
/// they run on the caller's task or on the handler's task.
///
/// An object holds at most 256 top-level fields on `coaty/3` and 24 on
/// `axoloty/1`. A codec from ``object(encode:decode:)`` holds at most 24 on both.
/// A larger object is not encodable, and a typed observer, responder or request
/// reports it as undecodable. A nested object has no such limit.
public struct RuntimeValueCodec<Value: Sendable>: Sendable {
    let encodeValue: @Sendable (Value, inout WireWriter) throws -> Void
    let decodeValue: @Sendable (ByteSlice, WireCodec) throws -> Value
    /// Whether the codec reads fields with the index of a `WireReader`.
    private(set) var isIndexed = false

    /// Creates a codec.
    ///
    /// `encode` must write exactly one complete value. Writing nothing, more
    /// than one value or malformed output fails the encoding. The one case the
    /// runtime cannot detect is two numbers written one after the other in JSON,
    /// which read as one longer number.
    ///
    /// - Parameters:
    ///   - encode: Writes `value` with the writer of the selected profile. A
    ///     thrown error fails the encoding.
    ///   - decode: Reads one complete value. The bytes are borrowed: copy what
    ///     you keep before the closure returns. A thrown error makes the value
    ///     undecodable.
    public init(
        encode: @escaping @Sendable (Value, inout WireWriter) throws -> Void,
        decode: @escaping @Sendable (ByteSlice, WireCodec) throws -> Value
    ) {
        self.encodeValue = encode
        self.decodeValue = decode
    }

    /// Creates a codec for an object-shaped value.
    ///
    /// The value is validated as one object before `decode` reads its fields.
    /// The object holds at most 24 top-level fields, in both directions and on
    /// both profiles, because the reader keeps an index of that size. For a
    /// larger object use ``json()`` or ``init(encode:decode:)``.
    ///
    /// - Parameters:
    ///   - encode: Writes `value` as one object.
    ///   - decode: Reads the fields of the object. The reader borrows its input:
    ///     copy what you keep before the closure returns.
    /// - Returns: The codec.
    public static func object(
        encode: @escaping @Sendable (Value, inout WireWriter) throws -> Void,
        decode: @escaping @Sendable (WireReader, WireCodec) throws -> Value
    ) -> Self {
        var valueCodec = Self(encode: encode) { bytes, codec in
            try RuntimeContractWire.requireFieldLimit(bytes, wire: codec, isIndexed: true)
            let result: Result<Value, any Error> = bytes.withBytes { pointer, count in
                Result {
                    let reader = codec.reader(
                        bytes: pointer.assumingMemoryBound(to: UInt8.self), length: count
                    )
                    try reader.validate()
                    return try decode(reader, codec)
                }
            }
            return try result.get()
        }
        valueCodec.isIndexed = true
        return valueCodec
    }
}

extension RuntimeValueCodec where Value == [UInt8] {
    /// Passes encoded bytes through unchanged.
    ///
    /// Unknown fields and number lexemes survive. The bytes belong to one wire
    /// profile: they must be one complete value of the transport's profile, and
    /// nothing transcodes them.
    public static var encoded: Self {
        Self(
            encode: { value, writer in
                try value.withUnsafeBufferPointer { buffer in
                    let slice = buffer.baseAddress.map { ByteSlice(bytes: $0, length: buffer.count) } ?? .empty
                    try RuntimeContractWire.requireFieldLimit(
                        slice,
                        wire: WireCodec(profile: writer.profile, maximumPayloadBytes: writer.capacity)
                    )
                    if writer.profile == .coaty3JSON {
                        try writer.writeNestedJSONValue(slice)
                    } else {
                        try writer.writeRawValue(slice)
                    }
                }
            },
            decode: { bytes, _ in
                bytes.withBytes { pointer, count in
                    Array(UnsafeRawBufferPointer(start: pointer, count: count))
                }
            }
        )
    }
}

private let jsonProfileReason =
    "RuntimeValueCodec.json() supports coaty/3 only; for axoloty/1 use RuntimeValueCodec.object or init(encode:decode:)"
private let jsonDateReason =
    "RuntimeValueCodec.json() has no date format; use a number or a string property"

extension RuntimeValueCodec where Value: Codable {
    /// Creates a JSON codec for a `Codable` value, for `coaty/3` only.
    ///
    /// On a transport that carries `axoloty/1`, no value can be encoded or
    /// decoded, and the reason names the profile. `publish` and requests throw
    /// `notEncodable`, and a received value is `undecodable`. A responder raises
    /// a `handlerFailed` diagnostic, so its requester waits for the deadline. That
    /// profile writes some values, such as UUIDs, in another form, so it needs
    /// ``object(encode:decode:)`` or ``init(encode:decode:)``.
    ///
    /// - Important: Decoding drops unknown fields and the exact text of numbers.
    ///   To change an object that another application owns, use ``encoded``.
    ///
    /// The value can be an object, an array, or a single number, string or
    /// Boolean. The usual limits apply: 256 top-level fields and the payload
    /// size. A Coaty object needs `objectId`, `coreType`, `objectType` and
    /// `name` as properties.
    ///
    /// Some types have special rules:
    ///
    /// - `UUID16` is lowercase text, as the runtime writes it. Foundation's
    ///   `UUID` is uppercase text, which differs from the runtime's identifiers
    ///   when a peer compares text.
    /// - `Double` and `Float` keep their exact value. NaN and infinity fail.
    /// - `Date` fails in both directions, because no format is right for every
    ///   peer. Use a number or a string property.
    /// - `Data` is Base64 text.
    /// - An optional property that is `nil` is left out.
    /// - A dictionary becomes an object only with `String` or `Int` keys.
    ///
    /// - Returns: The codec.
    public static func json() -> Self {
        Self(
            encode: { value, writer in
                guard writer.profile == .coaty3JSON else {
                    throw RuntimeContractError.notEncodable(reason: jsonProfileReason)
                }
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
                encoder.dateEncodingStrategy = .custom { date, encoder in
                    throw EncodingError.invalidValue(
                        date, EncodingError.Context(codingPath: encoder.codingPath, debugDescription: jsonDateReason)
                    )
                }
                let bytes = Array(try encoder.encode(value))
                try RuntimeValueCodec<[UInt8]>.encoded.encodeValue(bytes, &writer)
            },
            decode: { bytes, wire in
                guard wire.profile == .coaty3JSON else {
                    throw RuntimeContractError.undecodable(reason: jsonProfileReason)
                }
                try RuntimeContractWire.requireFieldLimit(bytes, wire: wire)
                let decoder = JSONDecoder()
                decoder.dateDecodingStrategy = .custom { decoder in
                    throw DecodingError.dataCorrupted(
                        DecodingError.Context(codingPath: decoder.codingPath, debugDescription: jsonDateReason)
                    )
                }
                return try decoder.decode(Value.self, from: bytes.withBytes { Data(bytes: $0, count: $1) })
            }
        )
    }
}
