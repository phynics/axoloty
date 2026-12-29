// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyProtocol) import AxolotyWire

/// A local composition error. No peer capacities are inferred.
@_spi(AxolotyExperimental) @_spi(AxolotyRuntimeAdapter)
public enum ProtocolRouteError: Error, Equatable, Sendable {
    /// The namespace byte count is outside the supported range.
    case namespace(bytes: Int)
    /// The local limit is outside the wire reader's bounds.
    case limit(bytes: Int)
    /// The role needs more route bytes than the binding can carry.
    case route(ProtocolCapability, required: Int, limit: Int)
    /// A known startup envelope exceeds its local frame bound.
    case payload(ProtocolCapability, required: Int, limit: Int)
    /// A startup frame or filter is invalid.
    case invalid(ProtocolError.Code)

    var code: ProtocolError.Code {
        if case .invalid(let reason) = self { return reason }
        return .capacityExceeded
    }
}

/// The namespace and route ceiling of a single binding. Only lengths are
/// retained. Payload capacity stays with the codec and the caller's storage.
@_spi(AxolotyExperimental) @_spi(AxolotyRuntimeAdapter)
public struct ProtocolRouteBudget: Sendable {
    private let namespaceLength: UInt8
    private let limitMinusOne: UInt8

    /// Maximum encoded route length in bytes, excluding the terminator.
    public var maximumBytes: Int { Int(limitMinusOne) + 1 }

    /// Creates a budget for a binding with a validated namespace.
    ///
    /// - Parameters:
    ///   - namespaceBytes: Number of UTF-8 bytes in the literal namespace.
    ///   - maximumBytes: Local route limit, including prefix and identifiers.
    /// - Throws: `ProtocolRouteError` for an out-of-range size.
    public init(namespaceBytes: Int, maximumBytes: Int) throws(ProtocolRouteError) {
        guard (1...64).contains(namespaceBytes) else { throw .namespace(bytes: namespaceBytes) }
        guard (1...WireBufferConfig.maxTopicLength).contains(maximumBytes) else {
            throw .limit(bytes: maximumBytes)
        }
        self.namespaceLength = UInt8(namespaceBytes)
        self.limitMinusOne = UInt8(maximumBytes - 1)
    }

    /// Counts the same levels as TopicBuilder for a validated publication.
    ///
    /// - Parameters:
    ///   - profile: Profile selected at composition time.
    ///   - namespaceBytes: Namespace UTF-8 byte count.
    ///   - capability: Family determining the event and correlation levels.
    ///   - filterBytes: Decoded UTF-8 byte count, or nil for no filter.
    ///   - kind: Separator spelling for a present filter.
    /// - Returns: Encoded route bytes without a trailing terminator.
    @_spi(AxolotyRuntimeAdapter)
    public static func byteCount(
        profile: WireProfile, namespaceBytes: Int, capability: ProtocolCapability,
        filterBytes: Int?, kind: ProtocolEventTypeFilterKind
    ) -> Int {
        let prefix = profile.protocolName.utf8CodeUnitCount + profile.protocolVersion.utf8CodeUnitCount
        let filter = filterBytes.map { $0 + (kind == .objectType ? 2 : 1) } ?? 0
        // Four separators before the source UUID. Correlation adds a slash and another UUID.
        return prefix + namespaceBytes + capability.wireEventType.wireCode.utf8CodeUnitCount
            + 4 + filter + 36 + (capability.isOneWay ? 0 : 37)
    }

    /// Checks that each declared family has at least one legal route.
    /// Concrete filters are checked again on each publication.
    ///
    /// - Parameters:
    ///   - capabilities: The binding's declared families.
    ///   - profile: Profile selected by this binding.
    /// - Throws: `ProtocolRouteError` naming the first impossible family.
    public func validate(_ capabilities: ProtocolCapabilities, profile: WireProfile) throws(ProtocolRouteError) {
        for ordinal in 0..<ProtocolCapabilities.coatyCore3Count {
            guard let family = ProtocolCapability(rawValue: UInt8(ordinal)), capabilities.contains(family) else { continue }
            let unfiltered = family.wireEventType.validatesFilter(nil, isObjectType: false)
            try check(family, profile: profile, filterBytes: unfiltered ? nil : 1)
        }
    }

    /// Checks a known profile route, including its filter and both UUIDs when correlated.
    ///
    /// - Parameters:
    ///   - capability: The publication family.
    ///   - profile: Binding profile.
    ///   - filterBytes: Decoded filter length, or nil when absent.
    ///   - kind: Filter separator spelling.
    /// - Throws: `ProtocolRouteError` reporting the required and available lengths.
    public func check(
        _ capability: ProtocolCapability, profile: WireProfile,
        filterBytes: Int? = nil, kind: ProtocolEventTypeFilterKind = .direct
    ) throws(ProtocolRouteError) {
        if let filterBytes, !(1...WireBufferConfig.maxTopicLength).contains(filterBytes) {
            throw .invalid(.malformedFrame)
        }
        let required = Self.byteCount(
            profile: profile, namespaceBytes: Int(namespaceLength), capability: capability,
            filterBytes: filterBytes, kind: kind
        )
        guard required <= maximumBytes else { throw .route(capability, required: required, limit: maximumBytes) }
    }

    /// Checks both routes of an already encoded startup advertisement.
    ///
    /// - Parameters:
    ///   - payload: Borrowed complete envelope.
    ///   - codec: Binding codec with the local payload limit.
    /// - Returns: Number of publication slots required by this envelope.
    /// - Throws: `ProtocolRouteError` for an invalid or oversized envelope or route.
    @discardableResult
    public func checkAdvertisement(_ payload: ByteSlice, codec: WireCodec) throws(ProtocolRouteError) -> Int {
        guard payload.length <= codec.maximumPayloadBytes else {
            throw .payload(.advertise, required: payload.length, limit: codec.maximumPayloadBytes)
        }
        let reader = ProtocolPayloadReader(codec: codec)
        guard let object = reader.advertisedObject(in: payload) else { throw .invalid(.malformedPayload) }
        let operation = ProtocolLocalOperation.advertise(sourceID: .zero, payload: payload)
        let filters = reader.outboundEventTypeFilters(for: operation, advertised: object)
        try reader.checkPublicationFilters(filters, capability: .advertise, budget: self)
        return filters.secondary == nil ? 1 : 2
    }
}
