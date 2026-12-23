// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyProtocol
@_spi(AxolotyRuntimeAdapter) import AxolotyWire
import Foundation

// MARK: - Remote errors

extension RuntimeContractWire {
    /// The reply to `request` that carries a remote error and no result.
    ///
    /// A Resolve and a Retrieve carry it in `privateData`, as for raw handlers.
    static func remoteErrorPayload(
        code: Int, message: String, answering request: ProtocolCapability = .call, wire: WireCodec
    ) throws(RuntimeContractError) -> [UInt8] {
        let capacity = min(maximumRemoteErrorBytes, wire.maximumPayloadBytes)
        do {
            // The raw handler path writes its JSON error with `JSONSerialization`,
            // so this one does too: both send the same bytes.
            let error = switch wire.profile {
            case .coaty3JSON:
                Array(try JSONSerialization.data(
                    withJSONObject: ["code": code, "message": message] as [String: Any],
                    options: [.sortedKeys]
                ))
            case .axoloty1CBOR:
                try encodeValue(code, using: RuntimeValueCodec<Int>(
                    encode: { code, writer in
                        try writer.beginObject()
                        try writer.writeIntField("code", code)
                        try writer.writeComma()
                        try RuntimeWirePayload.writeStringField(&writer, "message", message)
                        try writer.endObject()
                    },
                    decode: { _, _ in code }
                ), wire: wire)
            }
            let event: OwnedWireEvent = switch request {
            case .discover:
                .resolve(try OwnedResolveWireData(
                    codec: wire, object: try RuntimeWirePayload.emptyObject(profile: wire.profile),
                    relatedObjects: nil, privateData: error
                ))
            case .query:
                .retrieve(try OwnedRetrieveWireData(
                    codec: wire, objects: try RuntimeWirePayload.emptyArray(profile: wire.profile),
                    privateData: error
                ))
            default:
                .returnEvent(try OwnedReturnWireData(codec: wire, result: nil, executionInfo: nil, error: error))
            }
            return try event.encodedBytes(capacity: capacity)
        } catch {
            throw .notEncodable(reason: "remote error could not be encoded")
        }
    }

    /// The error a Resolve, Retrieve or Complete reports instead of a result.
    ///
    /// A raw handler's `.remoteError` answers these with no object or an empty
    /// one and puts an integer `code` and a string `message` in `privateData`.
    /// Both are required, and a reply that carries a result is never an error.
    ///
    /// - Parameters:
    ///   - payload: The reply event.
    ///   - members: The members that can hold the result.
    ///   - readsErrorMember: Whether an `error` member also reports a failure
    ///     when the reply carries no result.
    ///   - wire: The codec of the transport's profile.
    static func replyError(
        _ payload: [UInt8], members: [StaticString], readsErrorMember: Bool = false, wire: WireCodec
    ) -> RuntimeTypedEventFailure? {
        let failure = try? withEnvelope(payload, wire: wire) { reader, _ -> RuntimeTypedEventFailure? in
            let results = members.compactMap { reader.readOptionalRaw($0) }
            // An `objectId` at the top level is a bare object result.
            guard results.allSatisfy({ isEmptyContainer($0, wire: wire) }),
                  reader.readField("objectId") == nil else { return nil }
            if readsErrorMember, let error = reader.readOptionalRaw("error") {
                return remoteFailure(error, wire: wire)
            }
            guard let data = reader.readOptionalRaw("privateData"),
                  case .remote(.some(let code), .some(let message)) = remoteFailure(data, wire: wire)
            else { return nil }
            return .remote(code: code, message: message)
        }
        return failure ?? nil
    }

    /// Whether `value` is an empty object or an empty array.
    private static func isEmptyContainer(_ value: ByteSlice, wire: WireCodec) -> Bool {
        value.withBytes { pointer, count in
            let bytes = UnsafeRawBufferPointer(start: pointer, count: count)
            switch wire.profile {
            case .axoloty1CBOR:
                return bytes.elementsEqual([0xA0]) || bytes.elementsEqual([0x80])
            case .coaty3JSON:
                let content = bytes.filter { ![0x20, 0x09, 0x0A, 0x0D].contains($0) }
                return content == Array("{}".utf8) || content == Array("[]".utf8)
            }
        }
    }

    /// Reads a remote error. A missing or mistyped field is `nil`.
    static func remoteFailure(_ error: ByteSlice, wire: WireCodec) -> RuntimeTypedEventFailure {
        error.withBytes { pointer, count in
            let reader = wire.reader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: count)
            guard (try? reader.validate()) != nil else { return .remote(code: nil, message: nil) }
            let message = string("message", reader: reader, wire: wire)
            return .remote(code: reader.readInt("code"), message: message)
        }
    }
}
