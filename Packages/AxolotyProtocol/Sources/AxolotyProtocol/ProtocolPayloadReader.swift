// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyProtocol) import AxolotyWire

/// Reads payloads and checks filters for ``ProtocolProcessor``.
///
/// These rules need the wire codec but no protocol state. The processor keeps
/// the state and the order of rejections. A returned `ByteSlice` borrows from
/// the payload or the frame that the caller passed in.
struct ProtocolPayloadReader: Sendable {
    enum ObjectRole {
        case other
        case ioSource
        case ioActor
    }

    struct PresenceLease {
        var leaseMS: UInt32
        var ownerEpoch: UInt32
    }

    enum PresenceParseResult {
        case success(PresenceLease?)
        case rejected(ProtocolError.Code)
    }

    let codec: WireCodec

    /// Decodes an Associate payload, or returns `nil` when it is malformed.
    func associateData(from payload: ByteSlice) -> AssociateWireData? {
        let reader = payload.withBytes { pointer, length in
            codec.reader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: length)
        }
        return try? AssociateWireData(from: reader)
    }

    /// Reads the optional presence lease and rejects one that is incomplete
    /// or out of range.
    func presenceLease(from payload: ByteSlice) -> PresenceParseResult {
        let reader = payload.withBytes { pointer, length in
            codec.reader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: length)
        }
        guard let advertised = try? AdvertiseWireData(from: reader) else {
            return .rejected(.malformedPayload)
        }
        let declaredLease = advertised.leaseMS
        let declaredEpoch = advertised.ownerEpoch
        guard (declaredLease == nil) == (declaredEpoch == nil) else {
            return .rejected(.malformedPayload)
        }
        guard let declaredLease, let declaredEpoch else { return .success(nil) }
        guard (1_000...3_600_000).contains(declaredLease),
              (1...2_147_483_647).contains(declaredEpoch) else {
            return .rejected(.malformedPayload)
        }
        return .success(PresenceLease(
            leaseMS: UInt32(declaredLease),
            ownerEpoch: UInt32(declaredEpoch)
        ))
    }

    func deliveryKey(for frame: BorrowedProtocolFrame) -> BorrowedProtocolDeliveryKey {
        switch frame.routingKey.capability {
        case .advertise:
            if let objectType = advertisedObjectType(frame.payload) {
                return .advertiseFilter(objectType)
            }
            if let filter = frame.eventTypeFilter { return .advertiseFilter(filter) }
        case .channel:
            if let channel = frame.eventTypeFilter { return .channel(channel) }
        case .associate:
            if let associate = associateData(from: frame.payload) {
                return .ioActor(associate.ioActorId)
            }
        default: break
        }
        return .capability(frame.routingKey.capability)
    }

    static func deliveryKeyFits(_ key: BorrowedProtocolDeliveryKey) -> Bool {
        switch key {
        case .advertiseFilter(let value), .channel(let value):
            return value.length <= 128
        default:
            return true
        }
    }

    func validatePublicationFilter(
        _ value: ByteSlice?,
        kind: ProtocolEventTypeFilterKind,
        eventType: WireEventType,
        decodesJSON: Bool
    ) -> ProtocolError.Code? {
        if let value, decodesJSON, value.findByteIndex(0x5C) != nil {
            var storage = InlineArray<128, UInt8>(repeating: 0)
            do throws(WireDecodeError) {
                let length = try codec.copyDecodedString(value, into: &storage)
                let valid = withUnsafeBytes(of: storage) { bytes in
                    eventType.validatesFilter(
                        ByteSlice(bytes: bytes.baseAddress!.assumingMemoryBound(to: UInt8.self), length: length),
                        isObjectType: kind == .objectType
                    )
                }
                return valid ? nil : .malformedFrame
            } catch {
                if case .payloadExceedsLimit = error.reason { return .capacityExceeded }
                return .malformedFrame
            }
        }
        if let value, value.length > 128 {
            return eventType == .advertise || eventType == .update ? .capacityExceeded : .malformedFrame
        }
        return eventType.validatesFilter(value, isObjectType: kind == .objectType) ? nil : .malformedFrame
    }

    private func advertisedObjectType(_ payload: ByteSlice) -> ByteSlice? {
        advertisedObjectField("objectType", payload: payload)
    }

    func advertisedObjectRole(_ payload: ByteSlice) -> ObjectRole {
        guard let coreType = advertisedObjectField("coreType", payload: payload) else { return .other }
        if coreType.equals("IoSource") { return .ioSource }
        if coreType.equals("IoActor") { return .ioActor }
        return .other
    }

    private func advertisedObjectField(_ field: StaticString, payload: ByteSlice) -> ByteSlice? {
        payload.withBytes { pointer, length in
            let reader = codec.reader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: length)
            guard let object = reader.readField("object") else { return nil }
            return object.withBytes { objectPointer, objectLength in
                let objectReader = codec.reader(
                    bytes: objectPointer.assumingMemoryBound(to: UInt8.self),
                    length: objectLength
                )
                return objectReader.readString(field)
            }
        }
    }

    typealias PublicationFilters = (
        primary: (value: ByteSlice, kind: ProtocolEventTypeFilterKind)?,
        secondary: (value: ByteSlice, kind: ProtocolEventTypeFilterKind)?
    )

    func outboundEventTypeFilters(for operation: ProtocolLocalOperation) -> PublicationFilters {
        switch operation.capability {
        case .advertise, .update:
            guard let coreType = advertisedObjectField("coreType", payload: operation.payload) else {
                return (nil, nil)
            }
            let decodesJSON = codec.profile == .coaty3JSON
            guard let objectType = advertisedObjectType(operation.payload),
                  !Self.isCanonicalObjectType(objectType, for: coreType, decodesJSON: decodesJSON) else {
                return ((coreType, .direct), nil)
            }
            return ((coreType, .direct), (objectType, .objectType))
        case .channel, .call, .associate:
            return (operation.operationName.map { ($0, .direct) }, nil)
        default:
            return (nil, nil)
        }
    }

    private static func sliceEquals(
        _ value: ByteSlice,
        _ literal: StaticString,
        decodesJSON: Bool
    ) -> Bool {
        decodesJSON ? value.semanticEquals(literal) : value.equals(literal)
    }

    private static func canonicalObjectType(
        for coreType: ByteSlice,
        decodesJSON: Bool
    ) -> StaticString? {
        if sliceEquals(coreType, "CoatyObject", decodesJSON: decodesJSON) { return "coaty.CoatyObject" }
        if sliceEquals(coreType, "User", decodesJSON: decodesJSON) { return "coaty.User" }
        if sliceEquals(coreType, "Annotation", decodesJSON: decodesJSON) { return "coaty.Annotation" }
        if sliceEquals(coreType, "Task", decodesJSON: decodesJSON) { return "coaty.Task" }
        if sliceEquals(coreType, "IoSource", decodesJSON: decodesJSON) { return "coaty.IoSource" }
        if sliceEquals(coreType, "IoActor", decodesJSON: decodesJSON) { return "coaty.IoActor" }
        if sliceEquals(coreType, "IoNode", decodesJSON: decodesJSON) { return "coaty.IoNode" }
        if sliceEquals(coreType, "IoContext", decodesJSON: decodesJSON) { return "coaty.IoContext" }
        if sliceEquals(coreType, "Identity", decodesJSON: decodesJSON) { return "coaty.Identity" }
        if sliceEquals(coreType, "Log", decodesJSON: decodesJSON) { return "coaty.Log" }
        if sliceEquals(coreType, "Location", decodesJSON: decodesJSON) { return "coaty.Location" }
        if sliceEquals(coreType, "Snapshot", decodesJSON: decodesJSON) { return "coaty.Snapshot" }
        return nil
    }

    private static func isCanonicalObjectType(
        _ objectType: ByteSlice,
        for coreType: ByteSlice,
        decodesJSON: Bool
    ) -> Bool {
        guard let canonical = canonicalObjectType(for: coreType, decodesJSON: decodesJSON) else {
            return false
        }
        return sliceEquals(objectType, canonical, decodesJSON: decodesJSON)
    }

    /// The result of identifying an Advertise's embedded object.
    enum AdvertiseObjectIdentity {
        /// The embedded object map carries a UUID `objectId`.
        case identified(UUID16)
        /// The embedded object is not a map, or its `objectId` is missing,
        /// of the wrong kind, or not a UUID.
        case malformed
    }

    /// Identifies the advertised object from its embedded object map.
    ///
    /// CoatyJS requires a plain object with a non-empty string `objectId`.
    /// Axoloty tracks objects by ``UUID16``, so a non-UUID string cannot be
    /// tracked and is rejected. A non-map `object` and a missing or wrong-kind
    /// `objectId` are malformed rather than being keyed by the source ID.
    ///
    /// `@inline(never)` is load-bearing: inlining this into
    /// `ProtocolProcessor.processProfileInbound` adds about 1.5 KB to the
    /// stack slot of every inbound frame.
    @inline(never)
    func advertisedObjectIdentity(_ payload: ByteSlice) -> AdvertiseObjectIdentity {
        payload.withBytes { pointer, length in
            let reader = codec.reader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: length)
            guard let object = reader.readField("object") else { return .malformed }
            return object.withBytes { objectPointer, objectLength in
                let objectReader = codec.reader(
                    bytes: objectPointer.assumingMemoryBound(to: UInt8.self),
                    length: objectLength
                )
                do throws(WireDecodeError) {
                    try objectReader.validate()
                } catch {
                    return .malformed
                }
                guard let objectID = objectReader.readUUID("objectId") else { return .malformed }
                return .identified(objectID)
            }
        }
    }

    func validatePayload(_ payload: ByteSlice, for capability: ProtocolCapability) -> Bool {
        if capability == .ioValue {
            // IoValue payloads are bare application bytes on both profiles;
            // explicit JSON validation lives at JSON actor and encoder boundaries.
            return codec.isValidBareValue(payload)
        }
        return payload.withBytes { pointer, length in
            let reader = codec.reader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: length)
            switch capability {
            case .advertise:
                return (try? AdvertiseWireData(from: reader)) != nil
            case .deadvertise:
                return (try? DeadvertiseWireData(from: reader)) != nil
            case .associate:
                return (try? AssociateWireData(from: reader)) != nil
            case .ioValue:
                return true
            case .channel:
                return (try? ChannelWireData(from: reader)) != nil
            case .discover:
                return (try? DiscoverWireData(from: reader)) != nil
            case .query:
                return (try? QueryWireData(from: reader)) != nil
            case .call:
                return (try? CallWireData(from: reader)) != nil
            case .resolve:
                return (try? ResolveWireData(from: reader)) != nil
            case .retrieve:
                return (try? RetrieveWireData(from: reader)) != nil
            case .update:
                return (try? UpdateWireData(from: reader)) != nil
            case .complete:
                return (try? CompleteWireData(from: reader)) != nil
            case .returnEvent:
                return (try? ReturnWireData(from: reader)) != nil
            }
        }
    }
}
