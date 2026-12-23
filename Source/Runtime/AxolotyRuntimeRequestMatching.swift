// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@_spi(AxolotyRuntimeAdapter) import AxolotyWire

/// Selects the handler registration that a received action starts.
///
/// The first registration that matches wins, and a busy one has no fallback. A
/// raw registration matches the family and, for a Call, the operation. A typed
/// registration also matches the content of the request, which is read once and
/// only when a typed registration comes before every raw one.
///
/// A Discover that names only an object identifier can be for any type. When a
/// typed handler has no answer to it, the next typed registration is asked.
enum RuntimeRequestMatching {
    /// The largest `objectTypes` array that a typed registration matches, as
    /// for a JSON array.
    private static let maximumTypes = 512

    /// What a Discover or Query asks typed registrations for.
    private enum Wanted {
        /// One object by its identifier, of any type.
        case anyType
        /// Objects of the types in this encoded array.
        case types(ByteSlice)
    }

    static func registrationIndex(
        in registrations: [RuntimeHandlerRegistration],
        for action: OwnedProtocolAction, operation: String?, wire: WireCodec
    ) -> Int? {
        let capability = action.capability
        func isCandidate(_ index: Int) -> Bool {
            let registration = registrations[index]
            guard registration.capability == capability else { return false }
            return registration.operation == nil || registration.operation == operation
        }
        guard let first = registrations.indices.first(where: isCandidate) else { return nil }
        guard registrations[first].objectType != nil else { return first }
        let raw = registrations.indices.first { isCandidate($0) && registrations[$0].objectType == nil }
        guard case .deliver(let delivery) = action else { return raw }

        let typed = delivery.payload.withUnsafeBufferPointer { buffer -> Int? in
            guard let base = buffer.baseAddress,
                  let wanted = wantedObjects(by: wire.reader(bytes: base, length: buffer.count), capability)
            else { return nil }
            guard case .types(let types) = wanted else { return first }
            var match: Int?
            let isValid = visitStrings(in: types, wire: wire) { name in
                // Only an earlier registration can replace the match.
                for index in first..<(match ?? raw ?? registrations.count) where isCandidate(index) {
                    guard let objectType = registrations[index].objectType,
                          wire.isStringContent(name, equalTo: objectType) else { continue }
                    match = index
                    return
                }
            }
            return isValid ? match : nil
        }
        return typed ?? raw
    }

    /// The typed registration to ask after `index` answered `action` with nothing.
    ///
    /// Only a Discover that names an object by its identifier alone has one. A raw
    /// registration takes every Discover, so no registration after it is asked.
    static func registrationIndex(
        in registrations: [RuntimeHandlerRegistration], after index: Int,
        for action: OwnedProtocolAction, wire: WireCodec
    ) -> Int? {
        guard registrations.indices.contains(index), registrations[index].objectType != nil,
              case .deliver(let delivery) = action, action.capability == .discover else { return nil }
        let next = registrations.indices[(index + 1)...].first { registrations[$0].capability == .discover }
        guard let next, registrations[next].objectType != nil else { return nil }
        let isForAnyType = delivery.payload.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return false }
            let reader = wire.reader(bytes: base, length: buffer.count)
            guard case .anyType? = wantedObjects(by: reader, .discover) else { return false }
            return true
        }
        return isForAnyType ? next : nil
    }

    /// Returns `nil` for a request that only a raw registration can answer.
    private static func wantedObjects(by reader: WireReader, _ capability: ProtocolCapability) -> Wanted? {
        switch capability {
        case .discover:
            guard let request = try? DiscoverWireData(from: reader),
                  request.externalId == nil, request.coreTypes == nil else { return nil }
            if let objectID = request.objectId, UUID16(parsing: objectID) == nil { return nil }
            if let types = request.objectTypes { return .types(types) }
            return request.objectId == nil ? nil : .anyType
        case .query:
            guard let request = try? QueryWireData(from: reader), request.coreTypes == nil,
                  request.objectFilter == nil, request.objectJoinConditions == nil else { return nil }
            return request.objectTypes.map(Wanted.types)
        default:
            return nil
        }
    }

    /// Visits the encoded content of each string in `array`.
    ///
    /// - Returns: Whether `array` holds at most ``maximumTypes`` values, all strings.
    private static func visitStrings(
        in array: ByteSlice, wire: WireCodec, _ body: (ByteSlice) -> Void
    ) -> Bool {
        switch wire.profile {
        case .coaty3JSON:
            var isValid = true
            do throws(WireDecodeError) {
                try WireValueReader(array, maximumPayloadBytes: wire.maximumPayloadBytes).withArrayElements { element in
                    guard element.length >= 2, element.byte(at: 0) == UInt8(ascii: "\"") else {
                        isValid = false
                        return
                    }
                    body(element.subSlice(from: 1, length: element.length - 2))
                }
            } catch {
                return false
            }
            return isValid
        case .axoloty1CBOR:
            return array.withBytes { pointer, length in
                var reader = CBORReader(
                    bytes: pointer.assumingMemoryBound(to: UInt8.self), length: length, maximumStringLength: length
                )
                guard let count = try? reader.readArrayHeader(), count <= maximumTypes else { return false }
                for _ in 0..<count {
                    guard let name = try? reader.readTextString() else { return false }
                    body(name)
                }
                return true
            }
        }
    }
}

extension WireCodec {
    /// Whether encoded string content is `text`, which holds at most 128 UTF-8 bytes.
    func isStringContent(_ content: ByteSlice, equalTo text: String) -> Bool {
        // Only JSON content with a backslash differs from the text it encodes.
        guard profile == .coaty3JSON, content.findByteIndex(0x5C) != nil else { return content.utf8Equals(text) }
        var storage = InlineArray<128, UInt8>(repeating: 0)
        guard let length = try? copyDecodedString(content, into: &storage) else { return false }
        return withUnsafeBytes(of: storage) { bytes in
            ByteSlice(bytes: bytes.baseAddress!.assumingMemoryBound(to: UInt8.self), length: length).utf8Equals(text)
        }
    }
}
