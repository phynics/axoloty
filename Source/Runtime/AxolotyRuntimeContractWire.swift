// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire
import Foundation

/// A value that a contract codec could not encode or decode.
enum RuntimeContractError: Error, Sendable {
    case notEncodable(reason: String)
    case undecodable(reason: String)
}

/// Runs contract codecs and builds the event envelopes around their values.
///
/// The envelopes are the ones `AxolotyWire` encodes for every other host
/// publication. Everything here is synchronous and runs on the calling task.
enum RuntimeContractWire {
    /// Encodes one value and checks that the codec wrote exactly one.
    static func encodeValue<Value>(
        _ value: Value, using codec: RuntimeValueCodec<Value>, wire: WireCodec
    ) throws(RuntimeContractError) -> [UInt8] {
        let capacity = wire.maximumPayloadBytes
        // Zeroed pages are mapped lazily, so a large ceiling costs little.
        guard capacity > 0, let storage = calloc(capacity, 1) else {
            throw .notEncodable(reason: "no encoding buffer")
        }
        defer { free(storage) }
        let buffer = storage.assumingMemoryBound(to: UInt8.self)
        var writer = wire.writer(buffer: buffer, capacity: capacity)
        do {
            try codec.encodeValue(value, &writer)
        } catch {
            throw .notEncodable(reason: "the value codec failed: \(error)")
        }
        let length = writer.position
        guard writer.profile == wire.profile, length > 0, length <= capacity,
              !leftContainerOpen(writer),
              isOneValue(ByteSlice(bytes: buffer, length: length), wire: wire) else {
            throw .notEncodable(reason: "the value codec did not write exactly one complete value")
        }
        return Array(UnsafeBufferPointer(start: buffer, count: length))
    }

    /// An empty CBOR container that was opened and not closed looks complete.
    private static func leftContainerOpen(_ writer: WireWriter) -> Bool {
        guard writer.profile == .axoloty1CBOR, writer.position == 1 else { return false }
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

    // MARK: - Envelopes

    static func advertisePayload<Value>(
        _ value: Value, using codec: RuntimeValueCodec<Value>, wire: WireCodec
    ) throws(RuntimeContractError) -> [UInt8] {
        let object = try encodeValue(value, using: codec, wire: wire)
        return try envelope(wire) {
            .advertise(try OwnedAdvertiseWireData(codec: wire, object: object, privateData: nil))
        }
    }

    static func channelPayload<Value>(
        _ value: Value, using codec: RuntimeValueCodec<Value>, wire: WireCodec
    ) throws(RuntimeContractError) -> [UInt8] {
        let privateData = try encodeValue(value, using: codec, wire: wire)
        return try envelope(wire) {
            .channel(try OwnedChannelWireData(codec: wire, object: nil, objects: nil, privateData: privateData))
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

    private static func envelope(
        _ wire: WireCodec, _ event: () throws -> OwnedWireEvent
    ) throws(RuntimeContractError) -> [UInt8] {
        do {
            return try event().encodedBytes(capacity: wire.maximumPayloadBytes)
        } catch {
            throw .notEncodable(reason: "the value does not fit its event: \(error)")
        }
    }

    // MARK: - Decoding

    /// Decodes the parameters of a Call.
    ///
    /// A payload with neither `parameters` nor `filter` is read as bare
    /// parameters, which external producers send.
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
    /// An `error` wins over a `result`. A payload with neither, and without
    /// `executionInfo`, is read as a bare result, which external producers send.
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
                guard reader.readField("executionInfo") == nil else {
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

    /// Reads a remote error. A missing or mistyped field is `nil`.
    private static func remoteFailure(_ error: ByteSlice, wire: WireCodec) -> RuntimeTypedEventFailure {
        error.withBytes { pointer, count in
            let reader = wire.reader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: count)
            guard (try? reader.validate()) != nil else { return .remote(code: nil, message: nil) }
            let message: String? = reader.readString("message").flatMap { content in
                switch wire.profile {
                case .axoloty1CBOR:
                    return content.withBytes { pointer, count in
                        String(bytes: UnsafeRawBufferPointer(start: pointer, count: count), encoding: .utf8)
                    }
                case .coaty3JSON:
                    // The quoted value carries the escapes a JSON decoder resolves.
                    guard let quoted = reader.readField("message") else { return nil }
                    let data = quoted.withBytes { Data(bytes: $0, count: $1) }
                    return try? JSONDecoder().decode(String.self, from: data)
                }
            }
            return .remote(code: reader.readInt("code"), message: message)
        }
    }

    /// Lends the top-level object reader, and the whole payload, to `body`.
    private static func withEnvelope<Output>(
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
