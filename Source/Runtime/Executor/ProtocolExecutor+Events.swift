// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@_spi(AxolotyProtocol) import AxolotyWire

// Event delivery: selectors, registered streams and scoped observers.
extension ProtocolExecutor {
    func emitRegisteredEvents(for delivery: BorrowedProtocolDelivery, owned: OwnedProtocolAction, nowMS: UInt32, lease: RuntimeFrameLease? = nil, commitMS: UInt64? = nil) {
        let payload: [UInt8]
        switch owned {
        case .deliver(let value): payload = value.payload
        case .publish(let value): payload = value.payload
        case .associationChanged(let value): payload = value.delivery.payload
        case .externalRouteActivated, .externalRouteDeactivated: return
        }
        let fromPeer = !owned.isPublication && delivery.routingKey.sourceID != definition.sourceID
        let peerAnnouncement = fromPeer && delivery.routingKey.capability == .advertise
        let peerWithdrawal = fromPeer && delivery.routingKey.capability == .deadvertise
        let event = { (timeMS: UInt32) in
            var context = RuntimeEventContext(
                sourceID: delivery.routingKey.sourceID,
                correlationID: delivery.routingKey.correlationID,
                namespace: self.definition.namespace,
                route: delivery.routeClassification,
                channelIdentifier: self.channelIdentifier(for: delivery),
                receiptTimeMS: timeMS,
                provenance: owned.isPublication ? .local : .transport
            )
            // The processor stored or skipped the object before this delivery.
            if peerAnnouncement {
                if let objectID = self.advertisedObjectID(in: payload) {
                    let sourceID = delivery.routingKey.sourceID
                    let isTracked = self.processor.tracksPeerObject(objectID, of: sourceID)
                    context.isTracked = isTracked
                    context.reportsExpiry = self.reportsExpiry(
                        of: objectID, from: sourceID, isTracked: isTracked, payload: payload
                    )
                }
            }
            return RuntimeEventValue(
                family: self.eventFamily(for: delivery.routingKey.capability), context: context, value: payload
            )
        }
        if let commitMS, !orderedReaders.isEmpty {
            switch delivery.routingKey.capability {
            case .advertise, .deadvertise, .resolve, .channel:
                observeOrderedDelivery(event(nowMS), at: commitMS)
            default:
                break
            }
        }
        // The ordered reader has ordinals. Only the separate event and
        // expiry streams need a common ordering timestamp.
        let eventMS = peerAnnouncement || peerWithdrawal
            ? peerPresenceTime(receiptMS: nowMS, removes: peerWithdrawal) : nowMS
        let makeValue = { event(eventMS) }
        let matching = eventRegistrations.filter { registration in
            registration.continuation.isAccepting
                && registration.selectors.contains { matches($0, delivery: delivery) }
        }
        // All builder streams share one reservation for this payload.
        let eventLease = matching.isEmpty ? nil : reserveEvent(bytes: payload.count)
        let fits = eventBudget == nil || eventLease != nil
        for registration in matching {
            guard !fits || !registration.continuation.yield(makeValue(), lease: eventLease) else { continue }
            recordDroppedEvent()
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
        deliverToScopes(delivery, lease: lease, value: makeValue)
    }

    /// Reserves room for one unread event of a hosted runtime.
    ///
    /// If the budget is full, the streams that may lose old events make room,
    /// the one that holds the most bytes first.
    ///
    /// - Returns: `nil` without hosted limits, or if the event does not fit.
    func reserveEvent(bytes: Int) -> RuntimeFrameLease? {
        guard let eventBudget else { return nil }
        while !eventBudget.admits(bytes, afterReleasing: 0, bytes: 0) {
            let fullest = eventRegistrations
                .filter { $0.policy.dropsOldEvents }
                .map { (stream: $0.continuation, bytes: $0.continuation.heldBytes) }
                .max { $0.bytes < $1.bytes }
            let generalBytes = eventContinuation.heldBytes
            if let fullest, fullest.bytes > 0, fullest.bytes >= generalBytes {
                fullest.stream.evictOldest()
                recordDroppedEvent()
            } else if generalBytes > 0 {
                eventContinuation.evictOldest()
            } else {
                break
            }
        }
        return try? eventBudget.reserve(bytes)
    }

    private func recordDroppedEvent() {
        diagnosticsSnapshotValue.dispatchSaturation += 1
        emitAdmission(
            .applicationEvents,
            outcome: .dropped,
            capacity: definition.capacities.stream,
            detail: "application event stream is full"
        )
    }

    func matches(_ selector: RuntimeEventSelector, delivery: BorrowedProtocolDelivery) -> Bool {
        switch selector {
        case let .family(family):
            return eventFamily(for: delivery.routingKey.capability) == family
        case let .advertise(objectType):
            guard delivery.routingKey.capability == .advertise else { return false }
            guard let objectType else { return true }
            guard case let .advertiseFilter(filter) = delivery.deliveryKey else { return false }
            return contractCodec.isStringContent(filter, equalTo: objectType)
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
            // The processor has already accepted this publication.
            return reader.nestedObject("object")?.readString("objectType")
        }
    }

    private func channelIdentifier(for delivery: BorrowedProtocolDelivery) -> String? {
        guard delivery.routingKey.capability == .channel,
              case let .channel(identifier) = delivery.deliveryKey else { return nil }
        return identifier.asString()
    }

    func eventFamily(for capability: ProtocolCapability) -> RuntimeEventFamily {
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
