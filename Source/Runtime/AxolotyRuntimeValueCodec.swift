// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire

/// Encodes and decodes one complete value for a typed contract.
///
/// The transport selects the wire profile: `coaty/3` JSON or `axoloty/1` CBOR.
/// Both closures see that profile, through the writer and the codec, and may
/// behave differently per profile. They never run on the runtime's executor:
/// they run on the caller's task or on the handler's task.
///
/// An object holds at most `WireBufferConfig.maxIndexedFields` (24) top-level
/// fields, for every contract value. A larger one is not encodable, and
/// ``object(encode:decode:)`` cannot decode it. A CBOR writer also stops at 24
/// items in one array.
public struct RuntimeValueCodec<Value: Sendable>: Sendable {
    let encodeValue: @Sendable (Value, inout WireWriter) throws -> Void
    let decodeValue: @Sendable (ByteSlice, WireCodec) throws -> Value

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
        Self(encode: encode) { bytes, codec in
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
                    try writer.writeRawValue(slice)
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
