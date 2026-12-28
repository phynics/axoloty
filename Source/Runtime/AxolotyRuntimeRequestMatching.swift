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
            guard let base = buffer.baseAddress else { return nil }
            let reader = wire.reader(bytes: base, length: buffer.count)
            var match: Int?
            func matches(_ name: WireStringContent) -> Bool {
                // Only an earlier registration can replace the match.
                for index in first..<(match ?? raw ?? registrations.count) where isCandidate(index) {
                    guard var objectType = registrations[index].objectType else { continue }
                    let equal = objectType.withUTF8 { bytes in
                        guard let start = bytes.baseAddress else { return false }
                        return name.equals(utf8: ByteSlice(bytes: start, length: bytes.count))
                    }
                    if equal {
                        match = index
                        return true
                    }
                }
                return false
            }

            let decision: ProtocolDiscoverMatch
            switch capability {
            case .discover:
                guard let request = try? DiscoverWireData(from: reader) else { return nil }
                if request.objectId == nil {
                    decision = .evaluate(reader, request: request, matches: matches)
                } else {
                    guard isIdentifierRequest(request) else { return nil }
                    guard request.objectTypes != nil else { return first }
                    decision = .matchTypes(reader, matches: matches)
                }
            case .query:
                guard let request = try? QueryWireData(from: reader), request.coreTypes == nil,
                      request.objectFilter == nil, request.objectJoinConditions == nil,
                      request.objectTypes != nil else { return nil }
                decision = .matchTypes(reader, matches: matches)
            default:
                return nil
            }
            return decision == .match ? match : nil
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
            guard let request = try? DiscoverWireData(from: reader) else { return false }
            return request.objectTypes == nil && isIdentifierRequest(request)
        }
        return isForAnyType ? next : nil
    }

    /// The host also offers ID-only and ID-plus-type lookup.
    private static func isIdentifierRequest(_ request: DiscoverWireData) -> Bool {
        guard let id = request.objectId, request.externalId == nil, request.coreTypes == nil else { return false }
        return UUID16(parsing: id) != nil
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
