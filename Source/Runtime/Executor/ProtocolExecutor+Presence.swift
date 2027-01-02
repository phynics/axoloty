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
        /// Whether the transport took one complete Advertise of these bytes.
        var isAnnounced = false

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
        if let rejection = applicationObjectRejection(objectID: objectID, object: object) {
            return .rejected(rejection)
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
            envelope = try applicationEnvelope(object: object, leaseMS: leaseMS)
        } catch {
            return .rejected(error.code == .capacityExceeded ? .capacityExceeded : .malformedPayload)
        }
        if let existing {
            return existing.envelope == envelope ? .accepted : .rejected(.protocol(.duplicate))
        }
        guard localPresence.count < definition.capacities.protocolMaximumObjects else {
            return .rejected(.capacityExceeded)
        }
        return declarePresence(objectID: objectID, envelope: envelope, leaseMS: leaseMS)
    }

    /// Why the application cannot advertise `object` under `objectID`, if so.
    func applicationObjectRejection(objectID: UUID16, object: [UInt8]) -> RuntimeRejection? {
        guard object.count <= definition.capacities.protocolMaximumPayloadBytes else {
            outboundBudget?.recordOversize()
            return .capacityExceeded
        }
        let encodedID = object.withUnsafeBufferPointer { buffer -> UUID16? in
            guard let base = buffer.baseAddress else { return nil }
            let object = ByteSlice(bytes: base, length: buffer.count)
            return frameCodec.nestedObject(validating: object)?.readUUID("objectId")
        }
        guard encodedID == objectID else { return .malformedPayload }
        guard definition.identity?.id != objectID,
              !definition.registrations.ioEndpointRegistrations.contains(where: { $0.id.uuid == objectID }) else {
            return .protocol(.duplicate)
        }
        return nil
    }

    /// The Advertise of an application object, with a lease if there is one.
    func applicationEnvelope(object: [UInt8], leaseMS: UInt32?) throws(ProtocolError) -> [UInt8] {
        do throws(ProtocolError) {
            return try RuntimeWirePayload.advertiseEnvelope(
                object: object,
                leaseMS: leaseMS.map(Int.init),
                ownerEpoch: leaseMS == nil ? nil : presenceEpoch,
                profile: wireProfile,
                capacity: definition.capacities.protocolMaximumPayloadBytes
            )
        } catch {
            if error.code == .capacityExceeded { outboundBudget?.recordOversize() }
            throw error
        }
    }

    /// Advertises a leased object that the runtime does not hold, and keeps it.
    private func declarePresence(objectID: UUID16, envelope: [UInt8], leaseMS: UInt32) -> RuntimeReceipt {
        let lease: RuntimeFrameLease?
        do throws(RuntimeRetentionRejection) {
            lease = try reservePresence(envelope, replacing: nil)
        } catch {
            recordOutboundPressure(error)
            return .rejected(.capacityExceeded)
        }
        return declarePresence(objectID: objectID, envelope: envelope, leaseMS: leaseMS, lease: lease)
    }

    /// Reserves the bytes of a leased object for as long as the runtime keeps it.
    ///
    /// - Parameter replaced: The object that the runtime withdraws in the same turn.
    func reservePresence(
        _ envelope: [UInt8], replacing replaced: UUID16?
    ) throws(RuntimeRetentionRejection) -> RuntimeFrameLease? {
        guard let outboundBudget else { return nil }
        let declarations = localPresence.filter { $0.owner == .application && $0.objectID != replaced }
        let heldBytes = declarations.reduce(0) { $0 + $1.envelope.count }
        return try outboundBudget.reserve(envelope.count, declarations: (declarations.count, heldBytes))
    }

    func declarePresence(
        objectID: UUID16, envelope: [UInt8], leaseMS: UInt32, lease: RuntimeFrameLease?
    ) -> RuntimeReceipt {
        let intervalMS = presenceRefreshIntervalMS(leaseMS: leaseMS)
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
            record.isAnnounced = true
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

    /// The event time of a peer Advertise or Deadvertise.
    ///
    /// An expiry may overtake a stamped frame, so its time becomes a lower
    /// bound for the frames that the runtime processes after it. The times
    /// then never decrease in the order of processing. An Advertise takes
    /// the bound: a tie makes it win in the public comparison, even if all
    /// later renewals are silent. A removal must be later than the Advertise
    /// before it, so a Deadvertise at or behind the bound moves the bound by
    /// one millisecond. A single bound avoids retaining expired keys across
    /// the runtime's lifetime.
    func peerPresenceTime(receiptMS: UInt32, removes: Bool) -> UInt32 {
        guard let boundMS = peerPresenceBoundMS else { return receiptMS }
        // Past half the 32-bit range the comparison below means nothing.
        let nowMS = presenceClock.nowMS()
        guard boundMS >= nowMS || nowMS - boundMS <= UInt64(Int32.max) else { return receiptMS }
        let behindMS = Int32(bitPattern: UInt32(truncatingIfNeeded: boundMS) &- receiptMS)
        guard removes ? behindMS >= 0 : behindMS > 0 else { return receiptMS }
        if removes { peerPresenceBoundMS = boundMS + 1 }
        return UInt32(truncatingIfNeeded: removes ? boundMS + 1 : boundMS)
    }

    private func reportPresenceExpiry(sourceID: UUID16, objectID: UUID16, atMS: UInt64, hostLost: Bool = false) {
        // Withdrawals can have moved the bound past the clock by their count.
        // An expiry is a removal too and stays later than the events before it.
        let eventMS = peerPresenceBoundMS.map { $0 > atMS ? $0 + 1 : atMS } ?? atMS
        peerPresenceBoundMS = eventMS
        if !orderedReaders.isEmpty {
            observeOrderedExpiry(source: sourceID, object: objectID, reason: hostLost ? .hostLost : .expired, at: atMS)
        }
        let result = presenceExpiryContinuation.yield(
            RuntimePresenceExpiry(sourceID: sourceID, objectID: objectID, atMS: UInt32(truncatingIfNeeded: eventMS))
        )
        if case .dropped = result { diagnosticsSnapshotValue.presenceExpiriesDropped &+= 1 }
    }

    func resumePresence(nowMS: UInt64) {
        processor.resumePresence(nowMS: UInt32(truncatingIfNeeded: nowMS))
        peerLeases.restart(atMS: UInt32(truncatingIfNeeded: nowMS))
        presenceRefreshDeferred = false
        for index in localPresence.indices {
            localPresence[index].pendingBatch = nil
            // The replay drops a queued Advertise of a leased object, because the
            // lease at the peers covers the time to the next refresh. No peer has
            // the bytes of an object that was never announced, and the withdrawal
            // of the object that it replaces can be in the replay. It goes out at
            // the next timer tick.
            localPresence[index].nextRefreshAtMS = localPresence[index].isAnnounced
                ? localPresence[index].nextPhase(after: nowMS) : nowMS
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
