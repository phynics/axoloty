// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@_spi(AxolotyProtocol) import AxolotyWire

extension ProtocolExecutor {
    /// One local object that the runtime refreshes for its lease.
    struct LocalPresenceRecord {
        enum Owner { case runtime, application }

        let sourceID: UUID16
        let objectID: UUID16
        let owner: Owner
        let envelope: [UInt8]
        let lease: RuntimeFrameLease?
        let intervalMS: UInt64
        let phaseMS: UInt64
        var nextRefreshAtMS: UInt64 = 0
        var pendingBatch: RuntimePresencePublicationToken?

        func nextPhase(after nowMS: UInt64) -> UInt64 {
            let offset = (phaseMS + intervalMS - nowMS % intervalMS) % intervalMS
            return nowMS + (offset == 0 ? intervalMS : offset)
        }
    }
}

// Presence: local advertisements, lease refresh and peer expiry.
extension ProtocolExecutor {
    func peerTrackingSnapshot() -> RuntimePeerTrackingSnapshot? {
        guard state == .running else { return nil }
        var objects: [RuntimeTrackedPeerObject] = []
        objects.reserveCapacity(definition.capacities.protocolMaximumObjects)
        processor.forEachTrackedPeerObject { sourceID, objectID, leased in
            objects.append(RuntimeTrackedPeerObject(sourceID: sourceID, objectID: objectID, hasPresenceLease: leased))
        }
        return RuntimePeerTrackingSnapshot(objects: objects, transportEpoch: transportEpoch)
    }

    /// The bounded stream of peer objects removed by presence expiry.
    func presenceExpiries() -> AsyncStream<RuntimePresenceExpiry> { presenceExpiryStream }

    /// Publishes one local object with a presence lease and retains it for refresh.
    func advertisePresence(objectID: UUID16, object: [UInt8], leaseMS: UInt32) -> RuntimeReceipt {
        guard presencePolicy == .enabled else {
            return .rejected(.protocol(.unsupportedCapability))
        }
        guard state == .running else { return .rejected(.notRunning(state)) }
        guard (1_000...3_600_000).contains(leaseMS) else {
            return .rejected(.malformedPayload)
        }
        let maximumPayloadBytes = definition.capacities.protocolMaximumPayloadBytes
        guard object.count <= maximumPayloadBytes else {
            outboundBudget?.recordOversize()
            return .rejected(.capacityExceeded)
        }
        let encodedID = object.withUnsafeBufferPointer { buffer -> UUID16? in
            guard let base = buffer.baseAddress else { return nil }
            let object = ByteSlice(bytes: base, length: buffer.count)
            return frameCodec.nestedObject(validating: object)?.readUUID("objectId")
        }
        guard encodedID == objectID else { return .rejected(.malformedPayload) }
        guard definition.identity?.id != objectID,
              !definition.registrations.ioEndpointRegistrations.contains(where: { $0.id.uuid == objectID }) else {
            return .rejected(.protocol(.duplicate))
        }
        // Repeated declarations still need an exact envelope comparison.
        // A new hosted declaration can fail before allocating that envelope.
        let existing = localPresence.first { $0.objectID == objectID }
        if outboundBudget != nil, existing == nil {
            guard localPresence.count < definition.capacities.protocolMaximumObjects,
                  outboundContinuation != nil, remainingOutboundCapacity > 0 else {
                return .rejected(.capacityExceeded)
            }
        }
        let envelope: [UInt8]
        do {
            envelope = try RuntimeWirePayload.advertiseEnvelope(
                object: object,
                leaseMS: Int(leaseMS),
                ownerEpoch: presenceEpoch,
                profile: wireProfile,
                capacity: maximumPayloadBytes
            )
        } catch {
            guard error.code == .capacityExceeded else { return .rejected(.malformedPayload) }
            outboundBudget?.recordOversize()
            return .rejected(.capacityExceeded)
        }
        if let existing {
            return existing.envelope == envelope ? .accepted : .rejected(.protocol(.duplicate))
        }
        guard localPresence.count < definition.capacities.protocolMaximumObjects else {
            return .rejected(.capacityExceeded)
        }
        let intervalMS = presenceRefreshIntervalMS(leaseMS: leaseMS)
        let lease: RuntimeFrameLease?
        if let outboundBudget {
            let declarations = localPresence.filter { $0.owner == .application }
            let heldBytes = declarations.reduce(0) { $0 + $1.envelope.count }
            do throws(RuntimeRetentionRejection) {
                lease = try outboundBudget.reserve(envelope.count, declarations: (declarations.count, heldBytes))
            } catch {
                recordOutboundPressure(error)
                return .rejected(.capacityExceeded)
            }
        } else {
            lease = nil
        }
        let record = LocalPresenceRecord(
            sourceID: definition.sourceID,
            objectID: objectID,
            owner: .application,
            envelope: envelope,
            lease: lease,
            intervalMS: intervalMS,
            phaseMS: runtimePresencePhase(
                sourceID: definition.sourceID,
                objectID: objectID,
                intervalMS: intervalMS
            )
        )
        return publishPresenceAdvertisement(record, refreshIndex: nil, nowMS: presenceClock.nowMS())
    }

    private func presenceRefreshIntervalMS(leaseMS: UInt32) -> UInt64 {
        max(Self.presenceTickMS, UInt64(leaseMS) * 2 / 9)
    }

    private func presenceAdvertisementError(_ error: ProtocolError) -> AxolotyError {
        .invalidConfiguration(
            option: "presence",
            reason: error.code == .capacityExceeded
                ? "a leased runtime advertisement exceeds the configured payload bound"
                : "a leased runtime advertisement could not be encoded"
        )
    }

    /// Build the same leased wire images for startup preflight and publication.
    func presenceAnnouncements(
        leaseMS: Int, maximumPayloadBytes: Int
    ) throws(AxolotyError) -> [(objectID: UUID16, envelope: [UInt8])] {
        var announcements: [(objectID: UUID16, envelope: [UInt8])] = []
        do throws(ProtocolError) {
            if let identity = definition.identity {
                let envelope = try RuntimeWirePayload.cborAdvertise(
                    identity: identity, leaseMS: leaseMS, ownerEpoch: presenceEpoch, capacity: maximumPayloadBytes
                )
                announcements.append((identity.id, envelope))
            }
            for endpoint in typedIoState.endpointRegistrations {
                let envelope = try runtimeAdvertisePayload(
                    objectBytes: endpoint.objectBytes, profile: wireProfile,
                    leaseMS: leaseMS, ownerEpoch: presenceEpoch, capacity: maximumPayloadBytes
                )
                announcements.append((endpoint.id.uuid, envelope))
            }
        } catch {
            throw presenceAdvertisementError(error)
        }
        return announcements
    }

    /// Announces the identity and typed IO endpoints with the configured
    /// presence lease and installs their refresh records.
    ///
    /// - Parameters:
    ///   - epoch: The transport epoch of the attempt that announces.
    ///   - nowMS: The presence clock time used for the refresh phase.
    /// - Throws: ``AxolotyError`` when an envelope cannot be built or published.
    func announceRuntimePresence(epoch: UInt64, nowMS: UInt64) async throws(AxolotyError) {
        guard let configuration = definition.presence, presencePolicy == .enabled else { return }
        let announcements = try presenceAnnouncements(
            leaseMS: Int(configuration.leaseMS), maximumPayloadBytes: definition.capacities.protocolMaximumPayloadBytes
        )
        localPresence.removeAll { $0.owner == .runtime }
        guard localPresence.count + announcements.count <= definition.capacities.protocolMaximumObjects else {
            throw .invalidConfiguration(
                option: "presence",
                reason: "the object table cannot hold the identity and every typed IO endpoint"
            )
        }
        let intervalMS = presenceRefreshIntervalMS(leaseMS: configuration.leaseMS)
        presenceRefreshDeferred = false
        for announcement in announcements {
            let operation = RuntimeOperation.advertise(sourceID: definition.sourceID, payload: announcement.envelope)
            try await publishLifecycle(operation, epoch: epoch, nowMS: UInt32(truncatingIfNeeded: nowMS))
            if announcement.objectID == definition.identity?.id {
                // Publish the identity flag as soon as the identity succeeds,
                // so a later IO failure still lets stop withdraw it.
                lifecycleAdvertisementActive = true
            }
            guard epoch == transportEpoch else { return }
            var record = LocalPresenceRecord(
                sourceID: definition.sourceID,
                objectID: announcement.objectID,
                owner: .runtime,
                envelope: announcement.envelope,
                lease: nil, // Fixed identity and endpoint metadata, independently bounded.
                intervalMS: intervalMS,
                phaseMS: runtimePresencePhase(
                    sourceID: definition.sourceID,
                    objectID: announcement.objectID,
                    intervalMS: intervalMS
                )
            )
            record.nextRefreshAtMS = record.nextPhase(after: nowMS)
            localPresence.append(record)
        }
    }

    private func publishPresenceAdvertisement(
        _ record: LocalPresenceRecord,
        refreshIndex: Int?,
        nowMS: UInt64
    ) -> RuntimeReceipt {
        guard outboundContinuation != nil, remainingOutboundCapacity > 0 else {
            return .rejected(.capacityExceeded)
        }
        let operation = RuntimeOperation.advertise(sourceID: record.sourceID, payload: record.envelope)
        let token = RuntimePresencePublicationToken(
            sourceID: record.sourceID,
            objectID: record.objectID,
            transportEpoch: transportEpoch,
            batchID: nextPresenceBatchID
        )
        let isAnnouncement = refreshIndex == nil
        let outcome = processOutboundOperation(
            operation,
            nowMS: UInt32(truncatingIfNeeded: nowMS),
            maximumActionCount: remainingOutboundCapacity
        ) {
            var scheduled = record
            scheduled.nextRefreshAtMS = record.nextPhase(after: nowMS)
            scheduled.pendingBatch = token
            if let refreshIndex {
                localPresence[refreshIndex] = scheduled
            } else {
                localPresence.append(scheduled)
            }
            nextPresenceBatchID &+= 1
            dispatchActions(
                nowMS: isAnnouncement ? monotonicNowMS() : 0, payload: record.envelope,
                lease: record.lease, presence: (token, isAnnouncement)
            )
        }
        let receipt = receipt(for: outcome)
        if isAnnouncement {
            eventContinuation.yield(.transition(receipt))
            if case .accepted = receipt { recordLocalPresence(operation) }
        }
        return receipt
    }

    func startPresenceTimer(nowMS: UInt64) {
        guard state == .running else { return }
        presenceTask?.cancel()
        let epoch = transportEpoch
        presenceTask = Task { [weak self, clock = presenceClock] in
            var deadline = nowMS + Self.presenceTickMS
            while !Task.isCancelled {
                await clock.sleepUntilMS(deadline)
                guard !Task.isCancelled, let now = await self?.presenceTick(epoch: epoch) else { return }
                // Keep the cadence anchored when the executor misses ticks.
                let elapsedTicks = (max(now, deadline) - deadline) / Self.presenceTickMS
                deadline += (elapsedTicks + 1) * Self.presenceTickMS
            }
        }
    }

    func stopPresenceTimer(epoch: UInt64) async {
        let task = presenceTask
        task?.cancel()
        await task?.value
        guard transportEpoch == epoch else { return }
        presenceTask = nil
    }

    private func presenceTick(epoch: UInt64) -> UInt64? {
        guard !Task.isCancelled, state == .running, transportEpoch == epoch else { return nil }
        let nowMS = presenceClock.nowMS()
        if !orderedReaders.isEmpty { expireOrderedRounds(at: nowMS) }
        removePeerPresence(nowMS: nowMS)
        publishDuePresence(nowMS: nowMS)
        return nowMS
    }

    /// Publishes every due refresh that fits the outbound budget.
    ///
    /// A capacity rejection leaves the record due and marks the refresh
    /// deferred so the outbound pump retries it when it frees a slot.
    func publishDuePresence(nowMS: UInt64) {
        presenceRefreshDeferred = false
        let due = localPresence.indices.filter { index in
            let record = localPresence[index]
            return record.pendingBatch == nil && record.nextRefreshAtMS <= nowMS
        }.sorted { localPresence[$0].nextRefreshAtMS < localPresence[$1].nextRefreshAtMS }
        for index in due {
            guard state == .running, remainingOutboundCapacity > 0 else {
                presenceRefreshDeferred = true
                break
            }
            let receipt = publishPresenceAdvertisement(localPresence[index], refreshIndex: index, nowMS: nowMS)
            if case .rejected(.capacityExceeded) = receipt {
                presenceRefreshDeferred = true
                break
            }
        }
    }

    /// Makes every local object due soon, for a peer that has just been linked.
    ///
    /// The objects are spread over the next ticks, so that they fill at most half
    /// of the outbound queue at a time.
    func repeatPresence(nowMS: UInt64) {
        let batch = max(1, definition.capacities.dispatch / 2)
        for index in localPresence.indices {
            let dueMS = nowMS + UInt64(index / batch) * Self.presenceTickMS
            localPresence[index].nextRefreshAtMS = min(localPresence[index].nextRefreshAtMS, dueMS)
        }
        publishDuePresence(nowMS: nowMS)
    }

    /// Removes the objects whose lease ended and those of hosts that are gone.
    private func removePeerPresence(nowMS: UInt64) {
        let atMS = UInt32(truncatingIfNeeded: nowMS)
        var removed = false
        for _ in 0..<definition.capacities.protocolMaximumObjects {
            guard let expired = processor.expirePresence(nowMS: atMS) else { break }
            removed = true
            reportPresenceExpiry(sourceID: expired.sourceID, objectID: expired.objectID, atMS: nowMS)
        }
        for lease in peerLeases.takeExpired(nowMS: atMS) {
            reportPresenceExpiry(sourceID: lease.sourceID, objectID: lease.objectID, atMS: nowMS)
        }
        for host in takeLostHosts(nowMS: nowMS) {
            for lease in peerLeases.takeLeases(of: host.sourceID, ownerEpoch: host.ownerEpoch) {
                reportPresenceExpiry(sourceID: lease.sourceID, objectID: lease.objectID, atMS: nowMS, hostLost: true)
            }
            while let objectID = processor.endPresence(sourceID: host.sourceID, ownerEpoch: host.ownerEpoch) {
                removed = true
                reportPresenceExpiry(sourceID: host.sourceID, objectID: objectID, atMS: nowMS, hostLost: true)
            }
        }
        if removed {
            diagnosticsSnapshotValue.presenceGeneration = processor.stateInPlace().generation
        }
    }

    /// Keeps the lease of an accepted peer Advertise that found no slot, and
    /// forgets the lease of an object that has a slot again or was withdrawn.
    func followPeerLeases(_ capability: ProtocolCapability, sourceID: UUID16, payload: ByteSlice, nowMS: UInt32) {
        guard sourceID != definition.sourceID else { return }
        payload.withBytes { bytes, length in
            let envelope = frameCodec.reader(bytes: bytes.assumingMemoryBound(to: UInt8.self), length: length)
            switch capability {
            case .advertise:
                let isFull = processor.stateInPlace().activeObjects >= definition.capacities.protocolMaximumObjects
                guard isFull || !peerLeases.isEmpty, let objectID = advertisedObjectID(in: envelope) else { return }
                let key = RuntimePeerLeases.Key(sourceID: sourceID, objectID: objectID)
                guard let lease = advertisedLease(in: envelope, nowMS: nowMS),
                      !processor.tracksPeerObject(objectID, of: sourceID) else {
                    peerLeases.remove(key)
                    return
                }
                peerLeases.store(lease, for: key)
            case .deadvertise where !peerLeases.isEmpty:
                try? envelope.readIdentifierElements("objectIds") { objectID in
                    guard let objectID else { return }
                    peerLeases.remove(.init(sourceID: sourceID, objectID: objectID))
                }
            default:
                break
            }
        }
    }

    /// Whether ``presenceExpiries()`` is going to report the end of this lease.
    func reportsExpiry(of objectID: UUID16, from sourceID: UUID16, isTracked: Bool, payload: [UInt8]) -> Bool {
        guard presencePolicy == .enabled else { return false }
        guard isTracked else { return peerLeases.contains(.init(sourceID: sourceID, objectID: objectID)) }
        return payload.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return false }
            return advertisedLease(in: frameCodec.reader(bytes: base, length: buffer.count), nowMS: 0) != nil
        }
    }

    /// The processor accepted the envelope, so its presence fields are valid.
    private func advertisedLease(in envelope: WireReader, nowMS: UInt32) -> RuntimePeerLeases.Lease? {
        guard let leaseMS = envelope.readInt("leaseMs").flatMap(UInt32.init(exactly:)),
              let ownerEpoch = envelope.readInt("ownerEpoch").flatMap(UInt32.init(exactly:)) else { return nil }
        return .init(ownerEpoch: ownerEpoch, leaseMS: leaseMS, lastSeenMS: nowMS)
    }

    private func reportPresenceExpiry(sourceID: UUID16, objectID: UUID16, atMS: UInt64, hostLost: Bool = false) {
        if !orderedReaders.isEmpty {
            observeOrderedExpiry(source: sourceID, object: objectID, reason: hostLost ? .hostLost : .expired, at: atMS)
        }
        let result = presenceExpiryContinuation.yield(
            RuntimePresenceExpiry(sourceID: sourceID, objectID: objectID, atMS: UInt32(truncatingIfNeeded: atMS))
        )
        if case .dropped = result { diagnosticsSnapshotValue.presenceExpiriesDropped &+= 1 }
    }

    func resumePresence(nowMS: UInt64) {
        processor.resumePresence(nowMS: UInt32(truncatingIfNeeded: nowMS))
        peerLeases.restart(atMS: UInt32(truncatingIfNeeded: nowMS))
        presenceRefreshDeferred = false
        for index in localPresence.indices {
            localPresence[index].pendingBatch = nil
            localPresence[index].nextRefreshAtMS = localPresence[index].nextPhase(after: nowMS)
        }
    }

    /// Withdraws application-owned leases in declaration order.
    ///
    /// Runtime-owned identity and typed IO withdrawals follow separately so
    /// stop keeps its established ordering.
    ///
    /// - Throws: ``AxolotyError`` at the first transport failure so a dead
    ///   transport does not wait for one publish timeout per record.
    func withdrawApplicationPresence(epoch: UInt64) async throws(AxolotyError) {
        for record in localPresence where record.owner == .application {
            try await publishDeadvertisement(objectID: record.objectID, epoch: epoch, nowMS: monotonicNowMS())
        }
    }

    func withdrawIoEndpoints(epoch: UInt64) async throws(AxolotyError) {
        let nowMS = monotonicNowMS()
        for endpoint in definition.registrations.ioEndpointRegistrations {
            try await publishDeadvertisement(objectID: endpoint.id.uuid, epoch: epoch, nowMS: nowMS)
        }
    }

    func resetTransportPresence() {
        diagnosticsSnapshotValue.presenceUncertain = true
        diagnosticsSnapshotValue.presenceResets += 1
        let processorState = processor.stateInPlace()
        diagnosticsSnapshotValue.activeObjects = processorState.activeObjects
        diagnosticsSnapshotValue.presenceGeneration = processorState.generation
        let observation = RuntimePresenceObservation(
            sourceID: nil,
            objectID: nil,
            evidence: .transportReset,
            activeObjects: processorState.activeObjects,
            generation: processorState.generation
        )
        diagnosticsSnapshotValue.lastPresence = observation
        emit(RuntimeDiagnostic(
            kind: .presenceChanged,
            detail: "transport reset made peer presence uncertain",
            sequence: 0,
            timestampMS: 0,
            observation: .presence(observation)
        ))
    }

    func recordLocalPresence(_ operation: RuntimeOperation) {
        guard operation.capability == .advertise || operation.capability == .deadvertise else { return }
        let evidence: RuntimePresenceEvidence = operation.capability == .advertise
            ? .localAdvertisement
            : .localDeadvertisement
        recordPresence(
            capability: operation.capability,
            sourceID: operation.sourceID,
            payload: operation.payload,
            evidence: evidence
        )
    }

    func recordInboundPresence(
        capability: ProtocolCapability,
        sourceID: UUID16,
        payload: [UInt8]
    ) {
        let evidence: RuntimePresenceEvidence = capability == .advertise
            ? .peerAdvertisement
            : .peerDeadvertisement
        recordPresence(
            capability: capability,
            sourceID: sourceID,
            payload: payload,
            evidence: evidence
        )
    }

    private func recordPresence(
        capability: ProtocolCapability,
        sourceID: UUID16,
        payload: [UInt8],
        evidence: RuntimePresenceEvidence
    ) {
        guard capability == .advertise || capability == .deadvertise else { return }
        let processorState = processor.stateInPlace()
        let objectID = capability == .advertise ? advertisedObjectID(in: payload) : nil
        let observation = RuntimePresenceObservation(
            sourceID: sourceID,
            objectID: objectID,
            evidence: evidence,
            activeObjects: processorState.activeObjects,
            generation: processorState.generation
        )
        diagnosticsSnapshotValue.activeObjects = processorState.activeObjects
        diagnosticsSnapshotValue.presenceGeneration = processorState.generation
        diagnosticsSnapshotValue.presenceChanges &+= 1
        diagnosticsSnapshotValue.lastPresence = observation
        guard evidence == .peerAdvertisement || evidence == .peerDeadvertisement else { return }
        diagnosticsSnapshotValue.presenceUncertain = false
        emit(RuntimeDiagnostic(
            kind: .presenceChanged,
            detail: "object presence changed",
            sequence: 0,
            timestampMS: 0,
            observation: .presence(observation)
        ))
    }

    func advertisedObjectID(in payload: [UInt8]) -> UUID16? {
        let codec = frameCodec
        return payload.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return nil }
            return advertisedObjectID(in: codec.reader(bytes: base, length: buffer.count))
        }
    }

    func advertisedObjectID(in reader: WireReader) -> UUID16? {
        guard let object = reader.nestedObject("object"), object.hasValidKeys() else { return nil }
        return object.readUUID("objectId")
    }
}
