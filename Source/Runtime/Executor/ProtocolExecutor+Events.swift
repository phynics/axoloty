// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@_spi(AxolotyProtocol) import AxolotyWire

// Event delivery: selectors, registered streams and scoped observers.
extension ProtocolExecutor {
    func emitRegisteredEvents(for delivery: BorrowedProtocolDelivery, owned: OwnedProtocolAction, nowMS: UInt32, lease: RuntimeFrameLease? = nil) {
        let payload: [UInt8]
        switch owned {
        case .deliver(let value): payload = value.payload
        case .publish(let value): payload = value.payload
        case .associationChanged(let value): payload = value.delivery.payload
        case .externalRouteActivated, .externalRouteDeactivated: return
        }
        let makeValue = {
            RuntimeEventValue(
                family: self.eventFamily(for: delivery.routingKey.capability),
                context: RuntimeEventContext(
                    sourceID: delivery.routingKey.sourceID,
                    correlationID: delivery.routingKey.correlationID,
                    namespace: self.definition.namespace,
                    route: delivery.routeClassification,
                    channelIdentifier: self.channelIdentifier(for: delivery),
                    receiptTimeMS: nowMS,
                    provenance: owned.isPublication ? .local : .transport
                ),
                value: payload
            )
        }
        for registration in eventRegistrations {
            guard registration.selectors.contains(where: { matches($0, delivery: delivery) }) else { continue }
            let value = makeValue()
            if !registration.continuation.yield(value, lease: lease) {
                diagnosticsSnapshotValue.dispatchSaturation += 1
                emitAdmission(
                    .applicationEvents,
                    outcome: .dropped,
                    capacity: definition.capacities.stream,
                    detail: "application event stream is full"
                )
                switch registration.policy {
                case .failAfterDrop, .fail:
                    failRuntime(
                        code: .capacityExceeded,
                        detail: "strict application event stream is full",
                        diagnostic: .capacityExceeded
                    )
                case .dropOldest, .dropNewest, .coalesceLatest:
                    break
                }
            }
        }
        deliverToScopes(delivery, lease: lease, value: makeValue)
    }

    func matches(_ selector: RuntimeEventSelector, delivery: BorrowedProtocolDelivery) -> Bool {
        switch selector {
        case let .family(family):
            return eventFamily(for: delivery.routingKey.capability) == family
        case let .advertise(objectType):
            guard delivery.routingKey.capability == .advertise else { return false }
            guard let objectType else { return true }
            guard case let .advertiseFilter(filter) = delivery.deliveryKey else { return false }
            if wireProfile == .coaty3JSON, filter.findByteIndex(0x5C) != nil {
                var storage = InlineArray<128, UInt8>(repeating: 0)
                guard let length = try? WireCodec(profile: .coaty3JSON).copyDecodedString(filter, into: &storage) else {
                    return false
                }
                return withUnsafeBytes(of: storage) { bytes in
                    ByteSlice(bytes: bytes.baseAddress!.assumingMemoryBound(to: UInt8.self), length: length)
                        .utf8Equals(objectType)
                }
            }
            return filter.utf8Equals(objectType)
        case let .channel(identifier):
            guard delivery.routingKey.capability == .channel,
                  case let .channel(channel) = delivery.deliveryKey else { return false }
            return channel.utf8Equals(identifier)
        case let .ioActor(actorID):
            guard case let .ioActor(value) = delivery.deliveryKey else { return false }
            return value == actorID
        case let .correlatedResponse(capability, correlationID):
            guard delivery.routingKey.capability == capability else { return false }
            if delivery.routingKey.correlationID == correlationID { return true }
            if case let .correlated(_, requestID) = delivery.deliveryKey { return requestID == correlationID }
            return false
        }
    }

    func syntheticDelivery(for publication: BorrowedProtocolPublication) -> BorrowedProtocolDelivery? {
        let deliveryKey: BorrowedProtocolDeliveryKey
        let routeClassification: ProtocolRouteClassification
        switch publication.target {
        case .profile(let filter, _):
            routeClassification = .coaty
            switch publication.routingKey.capability {
            case .advertise:
                let objectType = advertisedObjectType(in: publication.payload)
                deliveryKey = (objectType ?? filter).map { .advertiseFilter($0) } ?? .capability(.advertise)
            case .channel: deliveryKey = filter.map { .channel($0) } ?? .capability(.channel)
            default: deliveryKey = .capability(publication.routingKey.capability)
            }
        case .associationRoute(_, let kind):
            routeClassification = kind
            deliveryKey = .capability(publication.routingKey.capability)
        }
        return BorrowedProtocolDelivery(
            routingKey: publication.routingKey,
            deliveryKey: deliveryKey,
            routeClassification: routeClassification,
            topic: nil,
            payload: publication.payload
        )
    }

    private func advertisedObjectType(in payload: ByteSlice) -> ByteSlice? {
        let codec = frameCodec
        return payload.withBytes { pointer, length in
            let reader = codec.reader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: length)
            guard let object = reader.readField("object") else { return nil }
            return object.withBytes { objectPointer, objectLength in
                let objectReader = codec.reader(
                    bytes: objectPointer.assumingMemoryBound(to: UInt8.self),
                    length: objectLength
                )
                return objectReader.readString("objectType")
            }
        }
    }

    private func channelIdentifier(for delivery: BorrowedProtocolDelivery) -> String? {
        guard delivery.routingKey.capability == .channel,
              case let .channel(identifier) = delivery.deliveryKey else { return nil }
        return identifier.asString()
    }

    private func eventFamily(for capability: ProtocolCapability) -> RuntimeEventFamily {
        switch capability {
        case .advertise: return .advertise
        case .deadvertise: return .deadvertise
        case .channel: return .channel
        case .associate: return .associate
        case .ioValue: return .ioValue
        case .discover: return .discover
        case .resolve: return .resolve
        case .query: return .query
        case .retrieve: return .retrieve
        case .update: return .update
        case .complete: return .complete
        case .call: return .call
        case .returnEvent: return .returnEvent
        }
    }
}
