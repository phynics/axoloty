// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyObjectModel
@_spi(AxolotyProtocol) import AxolotyWire

// Ingress: the transport pump, frame admission and inbound processing.
extension ProtocolExecutor {
    private func ingressOverflow(epoch: UInt64, rejection: RuntimeRetentionRejection?) {
        // Before `.running`, requireUsableSession() reports the overflow and
        // fails only that attempt.
        guard epoch == transportEpoch, state == .running else { return }
        diagnosticsSnapshotValue.ingressSaturation += 1
        failRuntime(
            code: .capacityExceeded,
            detail: rejection?.detail ?? "transport ingress queue is full",
            diagnostic: .capacityExceeded,
            observation: .admission(RuntimeAdmissionObservation(
                resource: .ingress,
                outcome: .rejected,
                capacity: rejection?.capacity ?? definition.capacities.ingress
            ))
        )
    }

    /// Admits frames for `epoch` into the bounded queue. They wait there until
    /// ``startTransportIngressPump(epoch:)``.
    func installTransportIngress(epoch: UInt64) {
        let ingressPipe = AsyncStream<RuntimeIngress>.makeStream(
            bufferingPolicy: .bufferingOldest(definition.capacities.ingress)
        )
        transportIngressStream = ingressPipe.stream
        transportIngressRelay.install(
            ingressPipe.continuation, epoch: epoch, capacity: definition.capacities.ingress
        )
    }

    func startTransportIngressPump(epoch: UInt64) {
        guard let stream = transportIngressStream else { return }
        transportIngressStream = nil
        transportIngressRelay.startReading(epoch: epoch)
        transportIngressTask = Task { [weak self, transportIngressRelay] in
            for await frame in stream {
                transportIngressRelay.frameTaken(epoch: epoch)
                guard !Task.isCancelled else { break }
                await self?.receiveTransport(frame, epoch: epoch)
            }
        }
    }

    func transportReceiveHandler() -> @Sendable (RuntimeInboundFrame) -> Void {
        { [weak self, ingressRelay = transportIngressRelay] frame in
            if let failure = ingressRelay.yield(frame) {
                Task { await self?.ingressOverflow(epoch: failure.epoch, rejection: failure.rejection) }
            }
        }
    }

    func receive(_ frame: RuntimeInboundFrame) -> RuntimeReceipt {
        guard state == .running else {
            return .rejected(.notRunning(state))
        }
        do throws(RuntimeRetentionRejection) {
            return receiveAdmitted(try RuntimeIngress(
                frame, budget: ingressBudget, maximumRouteBytes: definition.capacities.protocolMaximumTopicBytes,
                maximumPayloadBytes: definition.capacities.enforcesPublicationLimits
                    ? definition.capacities.protocolMaximumPayloadBytes : nil
            ))
        } catch {
            diagnosticsSnapshotValue.ingressSaturation += 1
            emitAdmission(.ingress, capacity: error.capacity, detail: error.detail)
            return .rejected(.capacityExceeded)
        }
    }

    private func receiveAdmitted(_ input: RuntimeIngress) -> RuntimeReceipt {
        guard case .frame(let held) = input else {
            emit(.init(kind: .capacityExceeded, detail: "inbound frame exceeds configured capacity"))
            eventContinuation.yield(.transition(.rejected(.capacityExceeded)))
            return .rejected(.capacityExceeded)
        }
        return processInbound(held.value, lease: held.lease)
    }

    private func processInbound(_ frame: RuntimeInboundFrame, lease: RuntimeFrameLease?) -> RuntimeReceipt {
        let outcome: ProtocolProcessOutcome
        var parseFailure: String?
        var inboundPresence: (ProtocolCapability, UUID16, [UInt8])?
        switch frame {
        case .profile(var topic, let payload, let nowMS):
            outcome = topic.withUTF8 { topicBuffer in
                guard let topicBase = topicBuffer.baseAddress else {
                    parseFailure = "topic is empty"
                    return .rejected(.malformedFrame)
                }
                let topicView = TopicView(topicBytes: topicBase, length: topicBuffer.count)
                return payload.withUnsafeBufferPointer { payloadBuffer in
                    let payloadSlice = payloadBuffer.baseAddress.map {
                        ByteSlice(bytes: $0, length: payloadBuffer.count)
                    } ?? .empty
                    do throws(ProtocolError) {
                        let borrowed = try BorrowedProtocolFrame(
                            topic: topicView,
                            payload: payloadSlice,
                            maximumTopicLength: definition.capacities.protocolMaximumTopicBytes
                        )
                        let capability = borrowed.routingKey.capability
                        let sourceID = borrowed.routingKey.sourceID
                        // Only an Associate queues outbound effects beside its
                        // delivery. Withdrawals are bounded by releaseCapacity.
                        let maximumActionCount = capability == .associate
                            ? min(definition.capacities.dispatch, remainingOutboundCapacity + 1)
                            : definition.capacities.dispatch
                        let mayRelease = capability == .deadvertise
                            || (capability == .advertise && presencePolicy == .enabled)
                        actionSink.prepare(
                            maximumActionCount: maximumActionCount,
                            releaseCapacity: mayRelease ? remainingReleaseCapacity : nil
                        )
                        let commitMS = orderedReaders.isEmpty ? nil : presenceClock.nowMS()
                        if let commitMS { expireOrderedRounds(at: commitMS) }
                        let processorNowMS = presencePolicy == .enabled && capability == .advertise
                            ? UInt32(truncatingIfNeeded: commitMS ?? presenceClock.nowMS())
                            : nowMS
                        let outcome = processor.processInbound(
                            .profile(borrowed),
                            nowMS: processorNowMS,
                            classifier: TransportRouteClassifier(transport: transport),
                            maximumTopicLength: definition.capacities.protocolMaximumTopicBytes,
                            sink: &actionSink
                        )
                        if outcome == .rejected(.malformedFrame) {
                            parseFailure = "route profile differs from the runtime profile"
                        }
                        if outcome == .rejected(.capacityExceeded) { recordInboundCapacityRejection() }
                        if case .accepted = outcome, isRepeatedAnswer(borrowed.routingKey, payload: payload, at: commitMS) {
                            actionSink.removeAll()
                            return .ignored
                        }
                        if case .accepted = outcome {
                            if presencePolicy == .enabled {
                                followPeerLeases(
                                    capability, sourceID: sourceID, payload: payloadSlice, nowMS: processorNowMS
                                )
                            }
                            if let commitMS, presencePolicy == .enabled,
                               capability == .advertise, actionSink.count == 0 {
                                observeOrderedRenewal(source: sourceID, payload: payload, receiptMS: nowMS, at: commitMS)
                            }
                            if (capability == .advertise || capability == .deadvertise),
                               hasDelivery(for: capability) {
                                inboundPresence = (capability, sourceID, payload)
                            }
                            dispatchActions(nowMS: nowMS, payload: payload, lease: lease, commitMS: commitMS)
                        }
                        return outcome
                    } catch {
                        parseFailure = runtimeErrorDetail(error)
                        return .rejected(error.code)
                    }
                }
            }
        case .externalIo(var route, let payload, let nowMS):
            let maximumTopicLength = definition.capacities.protocolMaximumTopicBytes
            guard route.utf8.count <= maximumTopicLength else {
                emit(.init(kind: .capacityExceeded, detail: "external IO route exceeds the configured topic byte limit"))
                outcome = .rejected(.capacityExceeded)
                break
            }
            guard !route.isEmpty else {
                return .rejected(.malformedPayload)
            }
            guard payload.count <= definition.capacities.protocolMaximumPayloadBytes else {
                emit(.init(kind: .capacityExceeded, detail: "external IO frame exceeds configured capacity"))
                outcome = .rejected(.capacityExceeded)
                break
            }
            outcome = route.withUTF8 { routeBuffer in
                guard let routeBase = routeBuffer.baseAddress else {
                    return .rejected(.malformedPayload)
                }
                return payload.withUnsafeBufferPointer { payloadBuffer in
                    let payloadSlice = payloadBuffer.baseAddress.map {
                        ByteSlice(bytes: $0, length: payloadBuffer.count)
                    } ?? .empty
                    let routeSlice = ByteSlice(bytes: routeBase, length: routeBuffer.count)
                    actionSink.removeAll()
                    actionSink.prepare(maximumActionCount: definition.capacities.dispatch)
                    let outcome = processor.processInbound(
                        .externalIo(route: routeSlice, payload: payloadSlice),
                        nowMS: nowMS,
                        classifier: TransportRouteClassifier(transport: transport),
                        maximumTopicLength: maximumTopicLength,
                        sink: &actionSink
                    )
                    if outcome == .rejected(.capacityExceeded) { recordInboundCapacityRejection() }
                    if case .accepted = outcome {
                        dispatchActions(nowMS: nowMS, payload: payload, lease: lease)
                    }
                    return outcome
                }
            }
        }
        if let parseFailure {
            diagnosticsSnapshotValue.malformedFrames += 1
            emit(.init(kind: .malformedFrame, detail: parseFailure))
        }
        if case .accepted = outcome, let inboundPresence {
            recordInboundPresence(
                capability: inboundPresence.0,
                sourceID: inboundPresence.1,
                payload: inboundPresence.2
            )
        }
        let receipt = receipt(for: outcome)
        eventContinuation.yield(.transition(receipt))
        guard case .accepted = receipt else { return receipt }
        return receipt
    }

    private func recordInboundCapacityRejection() {
        guard actionSink.rejectedActionCount != nil || actionSink.releaseBlocked else {
            emit(.init(kind: .capacityExceeded, detail: "inbound frame exceeds the protocol state capacity"))
            return
        }
        diagnosticsSnapshotValue.dispatchSaturation += 1
        emitAdmission(
            .dispatch,
            capacity: definition.capacities.dispatch,
            detail: "inbound frame needs more dispatch capacity than is free"
        )
    }

    private func hasDelivery(for capability: ProtocolCapability) -> Bool {
        (0..<actionSink.count).contains { index in
            guard case let .deliver(delivery)? = actionSink[index] else { return false }
            return delivery.routingKey.capability == capability
        }
    }

    func dispatchActions(
        nowMS: UInt32,
        payload: [UInt8],
        lease: RuntimeFrameLease?,
        presence: (token: RuntimePresencePublicationToken, isAnnouncement: Bool)? = nil,
        usesReplyRoom: Bool = false,
        commitMS: UInt64? = nil
    ) {
        var effects: [RuntimeQueuedTransportEffect] = []
        effects.reserveCapacity(actionSink.count)
        var changedSourceIDs: Set<ObjectID> = []
        var changedActorIDs: Set<ObjectID> = []
        for index in 0..<actionSink.count {
            guard let borrowed = actionSink[index] else { continue }
            let action = lease == nil ? borrowed.owned() : borrowed.owned(sharing: payload)
            // The passive test-only history would pin an entire budget on
            // a runtime with no conformance observer.
            if definition.capacities.hosted == nil { recordConformanceAction(action) }
            switch borrowed {
            case .deliver(let delivery):
                recordInboundResponse(delivery)
                emitRegisteredEvents(for: delivery, owned: action, nowMS: nowMS, lease: lease, commitMS: commitMS)
                dispatchToHandler(action, operation: operationName(for: delivery), lease: lease)
                dispatchIoActorIfRegistered(action, nowMS: nowMS, lease: lease)
            case .associationChanged(let transition):
                // A Deadvertise that removes an association endpoint reports
                // the released slots against the Deadvertise frame. That frame
                // already reached handlers and event streams as a delivery, so
                // only a wire Associate frame dispatches again here. An
                // Associate of this runtime has no topic. Its publication
                // already gave the application one event.
                if transition.delivery.routingKey.capability == .associate, transition.delivery.topic != nil {
                    recordInboundResponse(transition.delivery)
                    emitRegisteredEvents(for: transition.delivery, owned: action, nowMS: nowMS, lease: lease)
                    dispatchToHandler(action, operation: operationName(for: transition.delivery), lease: lease)
                }
                changedSourceIDs.insert(ObjectID(uuid: transition.sourceID))
                changedActorIDs.insert(ObjectID(uuid: transition.actorID))
            case .publish(let publication):
                if publication.isApplicationDelivery,
                   presence?.isAnnouncement != false,
                   let delivery = syntheticDelivery(for: publication) {
                    emitRegisteredEvents(for: delivery, owned: action, nowMS: nowMS, lease: lease)
                }
                if case .publish(let ownedPublication) = action {
                    if let presence {
                        effects.append(.presencePublication(
                            ownedPublication, token: presence.token, completesBatch: index == actionSink.count - 1
                        ))
                    } else if ownedPublication.routingKey.capability == .ioValue,
                       let token = pendingTypedIoToken {
                        effects.append(.typedIoPublication(ownedPublication, token: token))
                        pendingTypedIoToken = nil
                    } else {
                        retainForNewLinks(ownedPublication)
                        effects.append(usesReplyRoom ? .reservedReply(ownedPublication) : .publish(ownedPublication))
                    }
                }
            case .externalRouteActivated(let transition):
                effects.append(.externalRouteActivated(transition.owned()))
            case .externalRouteDeactivated(let transition):
                effects.append(.externalRouteDeactivated(transition.owned(), isRelease: actionSink.isReleaseBatch))
            }
        }
        actionSink.removeAll()
        enqueueTransportEffects(effects.map { RuntimeHeld(value: $0, lease: $0.isPublication ? lease : nil) })
        notifyIoObservers(sourceIDs: changedSourceIDs, actorIDs: changedActorIDs)
    }

    /// Admits one frame that the ingress pump of `epoch` dequeued.
    func receiveTransport(_ frame: RuntimeIngress, epoch: UInt64) {
        guard epoch == transportEpoch else {
            // A frame from a superseded transport epoch is routine during a
            // reconnect, not capacity exhaustion -- keep it out of the
            // capacity/saturation signal.
            emit(.init(kind: .staleTransportFrame, detail: "stale transport frame ignored"))
            return
        }
        _ = receiveAdmitted(frame)
    }

    /// Fails an attempt whose session cannot carry a running runtime.
    ///
    /// - Throws: ``RuntimeUnusableSession`` when the transport reported this
    ///   session lost, or when more frames arrived than the ingress queue holds.
    func requireUsableSession() throws(RuntimeUnusableSession) {
        guard !sessionLost else {
            throw RuntimeUnusableSession(
                code: .brokerUnavailable, detail: "the transport failed before the runtime was running"
            )
        }
        guard let overflow = transportIngressRelay.overflow else { return }
        let detail = overflow.rejection?.detail ?? "transport ingress queue is full"
        diagnosticsSnapshotValue.ingressSaturation += 1
        emitAdmission(
            .ingress, capacity: overflow.rejection?.capacity ?? definition.capacities.ingress, detail: detail
        )
        throw RuntimeUnusableSession(code: .capacityExceeded, detail: detail)
    }

    func operationName(for delivery: BorrowedProtocolDelivery) -> String? {
        guard delivery.routingKey.capability == .call, let topic = delivery.topic else { return nil }
        return topic.withBytes { pointer, length in
            let view = TopicView(topicBytes: pointer.assumingMemoryBound(to: UInt8.self), length: length)
            guard let filter = view.eventTypeFilter else { return nil }
            return filter.withBytes { filterPointer, filterLength in
                String(decoding: UnsafeBufferPointer(
                    start: filterPointer.assumingMemoryBound(to: UInt8.self),
                    count: filterLength
                ), as: UTF8.self)
            }
        }
    }

    func cancelIngressPump() {
        transportIngressRelay.finish()
        transportIngressStream = nil
        transportIngressTask?.cancel()
    }

    func cancelAndDrainIngressPump() async {
        let task = transportIngressTask
        cancelIngressPump()
        transportIngressTask = nil
        await task?.value
    }
}
