// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire

extension ProtocolExecutor {
    /// Emits one locally generated lifecycle publication through the bounded
    /// event registrations before it is handed to transport.
    func emitRegisteredEvents(for publication: OwnedProtocolPublication, nowMS: UInt32) {
        guard case .profile(let filter, let filterKind) = publication.target else { return }
        publication.payload.withUnsafeBufferPointer { payloadBuffer in
            let payload = payloadBuffer.baseAddress.map {
                ByteSlice(bytes: $0, length: payloadBuffer.count)
            } ?? .empty
            let emit = { (filterBytes: ByteSlice?) in
                let borrowed = BorrowedProtocolPublication(
                    routingKey: publication.routingKey,
                    target: .profile(eventTypeFilter: filterBytes, filterKind: filterKind),
                    payload: payload,
                    isApplicationDelivery: publication.isApplicationDelivery
                )
                guard let delivery = self.syntheticDelivery(for: borrowed) else { return }
                self.emitRegisteredEvents(for: delivery, owned: .publish(publication), nowMS: nowMS)
            }
            if let filter {
                filter.withUnsafeBufferPointer { buffer in
                    let bytes = buffer.baseAddress.map {
                        ByteSlice(bytes: $0, length: buffer.count)
                    }
                    emit(bytes)
                }
            } else {
                emit(nil)
            }
        }
    }

    /// Processes a lifecycle operation through the portable processor and
    /// waits for the resulting transport effects. Lifecycle sends
    /// must complete before startup/reconnect becomes ready or shutdown removes
    /// subscriptions, while ordinary publications continue through the
    /// bounded outbound pump. Does nothing once another lifecycle transition
    /// has superseded `epoch`.
    func publishLifecycle(
        _ operation: RuntimeOperation,
        epoch: UInt64,
        nowMS: UInt32,
        emitApplicationEvents: Bool = true
    ) async throws(AxolotyError) {
        guard epoch == transportEpoch else { return }
        var effects: [RuntimeQueuedTransportEffect] = []
        let outcome = processOutboundOperation(
            operation,
            nowMS: nowMS,
            maximumActionCount: definition.capacities.dispatch
        ) {
            effects.reserveCapacity(actionSink.count)
            for index in 0..<actionSink.count {
                guard let action = actionSink[index] else { continue }
                switch action {
                case .publish(let publication):
                    let owned = publication.owned()
                    if reportsLinks, presencePolicy == .disabled, operation.capability == .advertise {
                        links.announcements.append(owned)
                    }
                    effects.append(.publish(owned))
                case .externalRouteActivated(let transition):
                    effects.append(.externalRouteActivated(transition.owned()))
                case .externalRouteDeactivated(let transition):
                    effects.append(.externalRouteDeactivated(transition.owned()))
                case .deliver, .associationChanged:
                    break
                }
            }
            actionSink.removeAll()
        }
        guard case .accepted = outcome else {
            throw AxolotyError.runtime(
                code: .brokerUnavailable,
                reason: "lifecycle operation rejected by protocol: \(outcome)"
            )
        }

        for effect in effects {
            if emitApplicationEvents,
               case .publish(let publication) = effect,
               publication.isApplicationDelivery {
                emitRegisteredEvents(for: publication, nowMS: nowMS)
            }
            if case .externalRouteDeactivated(let transition, _) = effect {
                await releaseExternalRoute(transition, epoch: epoch)
                continue
            }
            try await performLifecycleEffect(effect.transportEffect(
                namespace: definition.namespace, profile: wireProfile,
                maximumPayloadBytes: definition.capacities.protocolMaximumPayloadBytes
            ), epoch: epoch)
        }
    }

    /// Applies one effect outside the outbound pump, after the effect that a
    /// superseded attempt may still have in flight.
    func performLifecycleEffect(_ effect: RuntimeTransportEffect, epoch: UInt64) async throws(AxolotyError) {
        await lifecycleEffectFinished()
        guard epoch == transportEpoch, !shutdownDeadlinePassed else { return }
        lifecycleEffectInFlight = true
        defer {
            lifecycleEffectInFlight = false
            for waiter in lifecycleEffectWaiters { waiter.resume() }
            lifecycleEffectWaiters.removeAll()
        }
        try await transport.perform(effect)
    }

    /// Releases one external route outside the outbound pump.
    ///
    /// A failure drops only this route, as in the outbound pump, so the
    /// withdrawals after it are still sent. A route that the transport never
    /// held needs no release.
    func releaseExternalRoute(_ transition: OwnedExternalRouteTransition, epoch: UInt64) async {
        guard transportExternalRoutes.contains(transition) else { return }
        var failure: AxolotyError?
        do {
            try await performLifecycleEffect(.externalRouteDeactivated(transition), epoch: epoch)
        } catch {
            failure = error
        }
        guard epoch == transportEpoch, let index = transportExternalRoutes.firstIndex(of: transition) else { return }
        transportExternalRoutes.remove(at: index)
        if let failure, !shutdownDeadlinePassed { reportExternalRouteFailure(transition, failure) }
    }

    func lifecycleEffectFinished() async {
        while lifecycleEffectInFlight {
            await withCheckedContinuation { lifecycleEffectWaiters.append($0) }
        }
    }

    func publishLifecycleAdvertisement(epoch: UInt64, nowMS: UInt32) async throws {
        links.announcements.removeAll()
        guard let identity = definition.identity else { return }
        let operation = RuntimeOperation.advertise(
            sourceID: identity.id,
            payload: try RuntimeLifecyclePayload.advertise(identity, profile: wireProfile)
        )
        try await publishLifecycle(operation, epoch: epoch, nowMS: nowMS)
        lifecycleAdvertisementActive = true
    }

    func makeTransportLastWill() throws(AxolotyError) -> RuntimeTransportLastWill? {
        guard let identity = definition.identity else { return nil }
        let endpoints = definition.registrations.ioEndpointRegistrations
        guard !endpoints.contains(where: { $0.id.uuid == identity.id }) else {
            throw .invalidConfiguration(option: "identity", reason: "an IO endpoint cannot reuse the identity object ID")
        }
        let routingKey: ProtocolRoutingKey
        let payload: [UInt8]
        do {
            routingKey = try ProtocolRoutingKey(capability: .deadvertise, sourceID: definition.sourceID)
            payload = try RuntimeLifecyclePayload.deadvertise(
                identity,
                endpoints: endpoints,
                capacity: definition.capacities.enforcesPublicationLimits
                    ? max(WireBufferConfig.maxPayloadSize, definition.capacities.protocolMaximumPayloadBytes)
                    : definition.capacities.protocolMaximumPayloadBytes,
                profile: wireProfile
            )
        } catch {
            throw .invalidConfiguration(
                option: "lastWill",
                reason: "cannot encode the identity and every IO endpoint in one bounded Deadvertise"
            )
        }
        let limit = definition.capacities.protocolMaximumPayloadBytes
        guard payload.count <= limit else {
            throw .invalidConfiguration(
                option: "protocolMaximumPayloadBytes", reason: "deadvertise requires \(payload.count) payload bytes, local limit \(limit)"
            )
        }
        let topic = try CoatyRoute.route(
            for: routingKey,
            namespace: definition.namespace,
            profile: wireProfile
        )
        return try RuntimeTransportLastWill(topic: topic, payload: payload, maximumPayloadBytes: definition.capacities.protocolMaximumPayloadBytes)
    }

    func publishDeadvertisement(objectID: UUID16, epoch: UInt64, nowMS: UInt32) async throws(AxolotyError) {
        // An explicit withdrawal may have retired this object already.
        // Retrying it would reject and abort the rest of graceful shutdown.
        guard !shutdownDeadlinePassed, processor.hasLocalObject(sourceID: definition.sourceID, objectID: objectID) else { return }
        let payload: [UInt8]
        do {
            payload = try RuntimeWirePayload.deadvertise(uuid: objectID, profile: wireProfile)
        } catch {
            throw .caught(error)
        }
        try await publishLifecycle(
            .deadvertise(sourceID: definition.sourceID, payload: payload),
            epoch: epoch,
            nowMS: nowMS,
            emitApplicationEvents: false
        )
    }

    func publishLifecycleDeadvertisement(epoch: UInt64, nowMS: UInt32) async throws(AxolotyError) {
        guard lifecycleAdvertisementActive, let identity = definition.identity else { return }
        try await publishDeadvertisement(objectID: identity.id, epoch: epoch, nowMS: nowMS)
        lifecycleAdvertisementActive = false
    }

    func processOutboundOperation(
        _ operation: RuntimeOperation,
        nowMS: UInt32,
        maximumActionCount: Int,
        releaseCapacity: Int = RuntimeActionSink.releaseCapacity,
        consumeAcceptedActions: () -> Void
    ) -> ProtocolProcessOutcome {
        actionSink.prepare(
            maximumActionCount: maximumActionCount,
            releaseCapacity: operation.capability == .deadvertise ? releaseCapacity : nil
        )
        let operationNameBytes: [UInt8] = operation.operationName.map { Array($0.utf8) } ?? []
        return operation.payload.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return .rejected(.malformedPayload) }
            let payload = ByteSlice(bytes: base, length: buffer.count)
            return operationNameBytes.withUnsafeBufferPointer { operationBuffer in
                // An absent optional filter is represented by an empty
                // temporary buffer here; do not turn that buffer into a
                // present zero-length route segment.
                let operationName: ByteSlice? = operationBuffer.count == 0
                    ? nil
                    : operationBuffer.baseAddress.map {
                        ByteSlice(bytes: $0, length: operationBuffer.count)
                    }
                let local: ProtocolLocalOperation
                do throws(ProtocolError) {
                    local = try ProtocolLocalOperation(
                        capability: operation.capability,
                        sourceID: operation.sourceID,
                        correlationID: operation.correlationID,
                        payload: payload,
                        requestTimeoutMS: operation.requestTimeoutMS,
                        operationName: operationName
                    )
                } catch {
                    return .rejected(error.code)
                }
                let replaced = presencePolicy == .enabled && operation.capability == .advertise
                    ? processor.nextReplacedPeerLease(nowMS: nowMS) : nil
                let outcome = processor.processOutbound(
                    local,
                    nowMS: nowMS,
                    classifier: TransportRouteClassifier(transport: transport),
                    sink: &actionSink
                )
                // The processor emits borrowed action views into `operation.payload`.
                // The caller must consume or own them before this buffer borrow ends.
                if case .accepted = outcome {
                    // A record under the runtime's own source is an echo, and
                    // `followPeerLeases` would never end its lease.
                    if let replaced, replaced.sourceID != definition.sourceID,
                       !processor.tracksPeerObject(replaced.objectID, of: replaced.sourceID) {
                        let isKept = peerLeases.store(
                            .init(
                                ownerEpoch: replaced.ownerEpoch, leaseMS: replaced.leaseMS, lastSeenMS: replaced.lastSeenMS
                            ),
                            for: .init(sourceID: replaced.sourceID, objectID: replaced.objectID),
                            displaced: true
                        )
                        // The report that was promised for this lease is lost.
                        if !isKept { diagnosticsSnapshotValue.presenceExpiriesDropped &+= 1 }
                    }
                    if !orderedReaders.isEmpty, operation.capability == .advertise {
                        observeOrderedDisplacement()
                    }
                    consumeAcceptedActions()
                }
                return outcome
            }
        }
    }
}
