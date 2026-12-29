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
    ///
    /// Keep the wire reader out of the common outbound frame (#1370).
    @inline(never)
    func associateData(from payload: ByteSlice) -> AssociateWireData? {
        let reader = payload.withBytes { pointer, length in
            codec.reader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: length)
        }
        return try? AssociateWireData(from: reader)
    }

    /// What the processor needs from the payload of an Advertise.
    ///
    /// The strings borrow from the payload.
    struct AdvertisedObject: ~Sendable {
        /// The presence lease, or the rejection of one that is incomplete or
        /// out of range. Only a processor with presence looks at it.
        var presence: PresenceParseResult
        var objectID: UUID16
        /// `nil` when the field is absent or not a string.
        var coreType: ByteSlice?
        /// `nil` when the field is absent or not a string.
        var objectType: ByteSlice?

        var role: ObjectRole {
            guard let coreType else { return .other }
            if coreType.equals("IoSource") { return .ioSource }
            if coreType.equals("IoActor") { return .ioActor }
            return .other
        }
    }

    /// What a valid payload tells the processor before it plans a transition.
    struct ValidatedContent: ~Sendable {
        /// The object of an Advertise, or `nil` for any other capability.
        var advertised: AdvertisedObject?
    }

    /// Validates a payload, and reads the object of an Advertise on the way.
    ///
    /// - Returns: The content, or `nil` for a malformed payload.
    func validatedContent(of payload: ByteSlice, for capability: ProtocolCapability) -> ValidatedContent? {
        guard capability == .advertise else {
            return validatePayload(payload, for: capability) ? ValidatedContent(advertised: nil) : nil
        }
        guard let object = advertisedObject(in: payload) else { return nil }
        return ValidatedContent(advertised: object)
    }

    /// Validates the payload of an Advertise and reads it once.
    ///
    /// The frame is read here, its keys are checked next, and one walk of the
    /// object reads the rest. Each step is a function of its own, so the large
    /// tables of the first two are never on the stack together.
    ///
    /// `@inline(never)` is load-bearing: inlining this into
    /// `ProtocolProcessor.processProfileInbound` adds its temporaries to the
    /// stack slot of every inbound frame.
    ///
    /// CoatyJS requires a non-empty string `objectId`. Axoloty tracks objects by
    /// ``UUID16``, so an object with any other string is malformed here.
    ///
    /// - Returns: The object, or `nil` for a malformed payload. This includes an
    ///   object that repeats a key, exceeds the work limit of that check, or
    ///   has no `objectId` that is a UUID.
    @inline(never)
    func advertisedObject(in payload: ByteSlice) -> AdvertisedObject? {
        guard let frame = advertiseFrame(in: payload), frame.object.hasValidKeys() else { return nil }
        let identity = frame.object.readIdentity()
        guard let objectID = identity.objectID else { return nil }
        return AdvertisedObject(
            presence: frame.presence,
            objectID: objectID,
            coreType: identity.coreType,
            objectType: identity.objectType
        )
    }

    /// Reads the frame of an Advertise. The keys of its object are not checked.
    ///
    /// `@inline(never)` is load-bearing: the index of the frame leaves the
    /// stack before the caller checks the keys of the object.
    @inline(never)
    private func advertiseFrame(
        in payload: ByteSlice
    ) -> (object: WireNestedObject, presence: PresenceParseResult)? {
        payload.withBytes { pointer, length in
            let reader = codec.reader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: length)
            guard let advertised = try? AdvertiseWireData(from: reader),
                  let object = reader.nestedObject("object") else { return nil }
            return (object, Self.presence(of: advertised))
        }
    }

    private static func presence(of advertised: AdvertiseWireData) -> PresenceParseResult {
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

    /// Returns the key that selects the handlers of an inbound frame.
    ///
    /// - Parameters:
    ///   - frame: The inbound frame.
    ///   - objectType: The object type of an Advertise.
    ///
    /// `@inline(never)` is load-bearing: inlining this into
    /// `ProtocolProcessor.processProfileInbound` adds the reader of an Associate,
    /// about 1.5 KB, to the stack slot of every inbound frame.
    @inline(never)
    func deliveryKey(for frame: BorrowedProtocolFrame, objectType: ByteSlice?) -> BorrowedProtocolDeliveryKey {
        switch frame.routingKey.capability {
        case .advertise:
            if let objectType { return .advertiseFilter(objectType) }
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

    /// Validate both routes before the sink reserves or appends the first one.
    /// Escaped JSON filters occupy their decoded length on the route.
    func checkPublicationFilters(
        _ filters: PublicationFilters, capability: ProtocolCapability, budget: ProtocolRouteBudget?
    ) throws(ProtocolRouteError) {
        let decodesJSON = codec.profile == .coaty3JSON && (capability == .advertise || capability == .update)
        func check(_ filter: (value: ByteSlice, kind: ProtocolEventTypeFilterKind)?) throws(ProtocolRouteError) {
            let kind = filter?.kind ?? .direct
            let length = try publicationFilterLength(
                filter?.value, kind: kind, eventType: capability.wireEventType, decodesJSON: decodesJSON
            )
            try budget?.check(capability, profile: codec.profile, filterBytes: length, kind: kind)
        }
        try check(filters.primary)
        if let secondary = filters.secondary { try check(secondary) }
    }

    func publicationFilterLength(
        _ value: ByteSlice?,
        kind: ProtocolEventTypeFilterKind,
        eventType: WireEventType,
        decodesJSON: Bool
    ) throws(ProtocolRouteError) -> Int? {
        if let value, decodesJSON, value.findByteIndex(0x5C) != nil {
            var storage = InlineArray<128, UInt8>(repeating: 0)
            let length: Int
            do throws(WireDecodeError) {
                length = try codec.copyDecodedString(value, into: &storage)
            } catch {
                if case .payloadExceedsLimit = error.reason { throw .invalid(.capacityExceeded) }
                throw .invalid(.malformedFrame)
            }
            let valid = withUnsafeBytes(of: storage) { bytes in
                eventType.validatesFilter(
                    ByteSlice(bytes: bytes.baseAddress!.assumingMemoryBound(to: UInt8.self), length: length),
                    isObjectType: kind == .objectType
                )
            }
            guard valid else { throw .invalid(.malformedFrame) }
            return length
        }
        if let value, value.length > 128 {
            throw .invalid(eventType == .advertise || eventType == .update ? .capacityExceeded : .malformedFrame)
        }
        guard eventType.validatesFilter(value, isObjectType: kind == .objectType) else { throw .invalid(.malformedFrame) }
        return value?.length
    }

    /// Borrows the `object` field of a payload. Its keys are not checked yet.
    ///
    /// `@inline(never)` is load-bearing: the index of the frame leaves the
    /// stack before the caller checks the keys of the object.
    @inline(never)
    private func embeddedObject(in payload: ByteSlice) -> WireNestedObject? {
        payload.withBytes { pointer, length in
            codec.reader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: length).nestedObject("object")
        }
    }

    typealias PublicationFilters = (
        primary: (value: ByteSlice, kind: ProtocolEventTypeFilterKind)?,
        secondary: (value: ByteSlice, kind: ProtocolEventTypeFilterKind)?
    )

    /// Returns the event type filters of a publication.
    ///
    /// - Parameters:
    ///   - operation: The operation to publish.
    ///   - advertised: The object of an Advertise, or `nil` for other operations.
    func outboundEventTypeFilters(
        for operation: ProtocolLocalOperation,
        advertised: AdvertisedObject?
    ) -> PublicationFilters {
        switch operation.capability {
        case .advertise:
            return objectFilters(coreType: advertised?.coreType, objectType: advertised?.objectType)
        case .update:
            // An Update has no identity check, so the keys are checked here.
            guard let object = embeddedObject(in: operation.payload), object.hasValidKeys() else { return (nil, nil) }
            let identity = object.readIdentity()
            return objectFilters(coreType: identity.coreType, objectType: identity.objectType)
        case .channel, .call, .associate:
            return (operation.operationName.map { ($0, .direct) }, nil)
        default:
            return (nil, nil)
        }
    }

    private func objectFilters(coreType: ByteSlice?, objectType: ByteSlice?) -> PublicationFilters {
        guard let coreType else { return (nil, nil) }
        guard let objectType,
              !Self.isCanonicalObjectType(objectType, for: coreType, decodesJSON: codec.profile == .coaty3JSON) else {
            return ((coreType, .direct), nil)
        }
        return ((coreType, .direct), (objectType, .objectType))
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

    /// Whether a payload is valid for its family. For a frame or an operation,
    /// use ``validatedContent(of:for:)``, which also returns the object of an
    /// Advertise.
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
