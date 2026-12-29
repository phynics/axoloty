// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@_spi(AxolotyProtocol) import AxolotyWire

// Requests: publication, the correlation ledger and its diagnostics.
extension ProtocolExecutor {
    func recordPendingCancellations(detail: String) {
        let cancelled = pendingRequestCapabilities
        pendingRequestCapabilities.removeAll(keepingCapacity: true)
        for (correlationID, capability) in cancelled {
            diagnosticsSnapshotValue.cancelledRequests &+= 1
            emit(RuntimeDiagnostic(
                kind: .requestCancelled,
                detail: detail,
                sequence: 0,
                timestampMS: 0,
                observation: .request(RuntimeRequestObservation(
                    capability: capability,
                    correlationID: correlationID,
                    outcome: .cancelled
                ))
            ))
        }
        diagnosticsSnapshotValue.pendingRequests = processor.stateInPlace().pendingCorrelations
    }

    func expire(nowMS: UInt32) -> Bool {
        guard state == .running else { return false }
        guard processor.expire(nowMS: nowMS) else { return false }
        let after = Set(pendingCorrelationIDs())
        // Diagnostics count caller requests once even if they used two slots.
        for correlationID in pendingRequestCapabilities.keys where !after.contains(correlationID) {
            recordExpiredRequest(correlationID)
        }
        diagnosticsSnapshotValue.pendingRequests = after.count
        for scope in scopes {
            if let correlationID = scope.correlationID, !after.contains(correlationID) {
                endScope(scope.id, .deadlineExpired)
            }
        }
        return true
    }

    private func recordExpiredRequest(_ correlationID: UUID16) {
        let capability = pendingRequestCapabilities.removeValue(forKey: correlationID)
        diagnosticsSnapshotValue.expiredRequests += 1
        emit(RuntimeDiagnostic(
            kind: .requestExpired,
            detail: "request deadline expired",
            sequence: 0,
            timestampMS: 0,
            observation: .request(RuntimeRequestObservation(
                capability: capability,
                correlationID: correlationID,
                outcome: .expired
            ))
        ))
    }

    /// Follows the processor after it freed slots for a new request.
    ///
    /// - Parameter overdue: The requests that were past their deadline before.
    private func recordFreedRequests(overdue: [UUID16]) {
        let pending = Set(pendingCorrelationIDs())
        for correlationID in pendingRequestCapabilities.keys where !pending.contains(correlationID) {
            if overdue.contains(correlationID) {
                recordExpiredRequest(correlationID)
            } else {
                pendingRequestCapabilities.removeValue(forKey: correlationID)
            }
        }
    }

    func cancel(correlationID: UUID16, duringModuleShutdown: Bool = false) -> Bool {
        guard admitsLocalWork(duringModuleShutdown: duringModuleShutdown) else { return false }
        guard let correlationID = processor.cancelRequest(correlationID: correlationID) else { return false }
        let capability = pendingRequestCapabilities.removeValue(forKey: correlationID)
        diagnosticsSnapshotValue.cancelledRequests &+= 1
        diagnosticsSnapshotValue.pendingRequests = processor.stateInPlace().pendingCorrelations
        emit(RuntimeDiagnostic(
            kind: .requestCancelled,
            detail: "request cancelled",
            sequence: 0,
            timestampMS: 0,
            observation: .request(RuntimeRequestObservation(
                capability: capability,
                correlationID: correlationID,
                outcome: .cancelled
            ))
        ))
        endRequestScope(correlationID: correlationID, .cancelled)
        if !orderedReaders.isEmpty { cancelOrderedRequest(correlationID) }
        return true
    }

    private func pendingCorrelationIDs() -> [UUID16] {
        var projection = ProtocolFixedStateSnapshot<256>()
        processor.copyStateInPlace(into: &projection)
        var identities: [UUID16] = []
        identities.reserveCapacity(projection.pendingCorrelationCount)
        for index in 0..<projection.pendingCorrelationCount {
            if let identity = projection.pendingCorrelationIDs[index] {
                identities.append(identity)
            }
        }
        return identities
    }

    func publish(
        _ operation: RuntimeOperation, nowMS: UInt32, duringModuleShutdown: Bool = false,
        reservation: RuntimeFrameLease? = nil, isHandlerReply: Bool = false
    ) -> RuntimeReceipt {
        if operation.capability == .channel, operation.operationName == nil {
            return rejectRequest(operation, .invalidOperationName)
        }
        if let operationName = operation.operationName,
           (operation.capability != .call && operation.capability != .channel && operation.capability != .associate)
            || !RuntimeOperationValidation.isValidCallOperation(operationName) {
            return rejectRequest(operation, .invalidOperationName)
        }
        guard !operation.payload.isEmpty else {
            return rejectRequest(operation, .malformedPayload)
        }
        let offlineOneWay = state == .reconnecting && operation.capability.isOneWay && operation.correlationID == nil
        if offlineOneWay || (outboundBudget != nil && admitsLocalWork(duringModuleShutdown: duringModuleShutdown)),
           operation.payload.count > definition.capacities.protocolMaximumPayloadBytes {
            outboundBudget?.recordOversize()
            emit(.init(kind: .capacityExceeded, detail: "outbound frame exceeds configured capacity"))
            return rejectRequest(operation, .capacityExceeded)
        }
        if presencePolicy == .enabled, operation.capability == .advertise,
           let rejection = genericAdvertisementRejection(operation) {
            return .rejected(rejection)
        }
        let withdrawals = managedWithdrawalIDs(operation)
        if state == .reconnecting {
            guard operation.capability.isOneWay, operation.correlationID == nil, withdrawals.isEmpty else {
                return rejectRequest(operation, .notRunning(state))
            }
            if let budget = processor.routeBudgetInPlace(), let rejection = offlineRejection(operation, budget: budget) {
                return rejectRequest(operation, rejection)
            }
            guard offlineOperations.count < definition.capacities.dispatch else {
                diagnosticsSnapshotValue.dispatchSaturation += 1
                emitAdmission(
                    .dispatch,
                    capacity: definition.capacities.dispatch,
                    detail: "offline dispatch queue is full"
                )
                return rejectRequest(operation, .capacityExceeded)
            }
            let held: RuntimeHeld<RuntimeOperation>
            do throws(RuntimeRetentionRejection) {
                held = try operation.retained(in: outboundBudget)
            } catch {
                recordOutboundPressure(error)
                return rejectRequest(operation, .capacityExceeded)
            }
            offlineOperations.append(held)
            eventContinuation.yield(.transition(.accepted))
            return .accepted
        }
        guard admitsLocalWork(duringModuleShutdown: duringModuleShutdown) else {
            return rejectRequest(operation, .notRunning(state))
        }
        let usesReplyRoom = isHandlerReply && remainingOutboundCapacity <= 0 && remainingReplyCapacity > 0
        guard remainingOutboundCapacity > 0 || usesReplyRoom else {
            diagnosticsSnapshotValue.dispatchSaturation += 1
            emitAdmission(
                .dispatch,
                capacity: definition.capacities.dispatch,
                detail: "outbound dispatch queue is full"
            )
            return rejectRequest(operation, .capacityExceeded)
        }
        let held: RuntimeHeld<RuntimeOperation>
        do throws(RuntimeRetentionRejection) {
            if let reservation {
                held = RuntimeHeld(value: operation, lease: reservation)
            } else {
                held = try operation.retained(in: outboundBudget)
            }
        } catch {
            recordOutboundPressure(error)
            return rejectRequest(operation, .capacityExceeded)
        }
        let maximumActionCount = maximumOutboundActions(
            of: operation.capability, queueSpace: usesReplyRoom ? 1 : remainingOutboundCapacity
        )
        let processorNowMS = presencePolicy == .enabled && operation.capability == .advertise
            ? UInt32(truncatingIfNeeded: presenceClock.nowMS())
            : nowMS
        // A request takes up to two slots. The processor frees slots only when
        // too few are left.
        let mayFreeRequests = isRequestCapability(operation.capability)
            && processor.stateInPlace().pendingCorrelations + 2 > definition.capacities.protocolMaximumPendingCorrelations
        let overdue = mayFreeRequests
            ? pendingRequestCapabilities.keys.filter { processor.isOverdue(correlationID: $0, nowMS: nowMS) }
            : nil
        let outcome = processOutboundOperation(
            held.value,
            nowMS: processorNowMS,
            maximumActionCount: maximumActionCount,
            releaseCapacity: remainingReleaseCapacity
        ) {
            if !withdrawals.isEmpty {
                localPresence.removeAll {
                    $0.sourceID == operation.sourceID && withdrawals.contains($0.objectID)
                }
            }
            dispatchActions(nowMS: nowMS, payload: held.value.payload, lease: held.lease, usesReplyRoom: usesReplyRoom)
        }
        let receipt = receipt(for: outcome)
        recordRequestReceipt(operation, receipt: receipt, overdue: overdue)
        eventContinuation.yield(.transition(receipt))
        if case .accepted = receipt {
            recordLocalPresence(operation)
        }
        return receipt
    }

    /// Returns how many actions an operation can emit into `queueSpace` slots.
    ///
    /// The association change that an Associate reports takes no queue slot.
    private func maximumOutboundActions(of capability: ProtocolCapability, queueSpace: Int) -> Int {
        capability == .associate ? queueSpace + 1 : queueSpace
    }

    private func admitsLocalWork(duringModuleShutdown: Bool) -> Bool {
        state == .running || (duringModuleShutdown && state == .stopping && outboundContinuation != nil)
    }

    private func genericAdvertisementRejection(_ operation: RuntimeOperation) -> RuntimeRejection? {
        let codec = frameCodec
        return operation.payload.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return .malformedPayload }
            let reader = codec.reader(bytes: base, length: buffer.count)
            guard reader.readField("leaseMs") == nil, reader.readField("ownerEpoch") == nil else {
                return .malformedPayload
            }
            guard operation.sourceID == definition.sourceID else { return nil }
            let objectID = advertisedObjectID(in: reader) ?? operation.sourceID
            return localPresence.contains(where: {
                $0.sourceID == operation.sourceID && $0.objectID == objectID
            }) ? .protocol(.duplicate) : nil
        }
    }

    private func managedWithdrawalIDs(_ operation: RuntimeOperation) -> Set<UUID16> {
        guard operation.capability == .deadvertise, operation.sourceID == definition.sourceID,
              !localPresence.isEmpty else { return [] }
        return operation.payload.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return [] }
            let reader = frameCodec.reader(bytes: base, length: buffer.count)
            var ids: Set<UUID16> = []
            do {
                try reader.readIdentifierElements("objectIds") { id in
                    if let id, localPresence.contains(where: {
                        $0.sourceID == operation.sourceID && $0.objectID == id
                    }) { ids.insert(id) }
                }
            } catch {
                // The processor supplies the structured rejection for invalid wire input.
                return []
            }
            return ids
        }
    }

    private func rejectRequest(
        _ operation: RuntimeOperation,
        _ rejection: RuntimeRejection
    ) -> RuntimeReceipt {
        recordRequestRejected(operation, rejection: rejection)
        return .rejected(rejection)
    }

    func isRequestCapability(_ capability: ProtocolCapability) -> Bool {
        switch capability {
        case .discover, .query, .update, .call: return true
        default: return false
        }
    }

    private func isResponseCapability(_ capability: ProtocolCapability) -> Bool {
        switch capability {
        case .resolve, .retrieve, .complete, .returnEvent: return true
        default: return false
        }
    }

    private func recordRequestRejected(_ operation: RuntimeOperation, rejection: RuntimeRejection) {
        guard isRequestCapability(operation.capability), let correlationID = operation.correlationID else { return }
        diagnosticsSnapshotValue.rejectedRequests &+= 1
        emit(RuntimeDiagnostic(
            kind: .requestRejected,
            detail: "request rejected",
            sequence: 0,
            timestampMS: 0,
            observation: .request(RuntimeRequestObservation(
                capability: operation.capability,
                correlationID: correlationID,
                outcome: .rejected,
                rejection: rejection
            ))
        ))
    }

    private func recordRequestReceipt(_ operation: RuntimeOperation, receipt: RuntimeReceipt, overdue: [UUID16]?) {
        guard isRequestCapability(operation.capability), let correlationID = operation.correlationID else { return }
        switch receipt {
        case .accepted:
            if let overdue { recordFreedRequests(overdue: overdue) }
            pendingRequestCapabilities[correlationID] = operation.capability
            diagnosticsSnapshotValue.acceptedRequests &+= 1
            diagnosticsSnapshotValue.pendingRequests = processor.stateInPlace().pendingCorrelations
            emit(RuntimeDiagnostic(
                kind: .requestAccepted,
                detail: "request accepted",
                sequence: 0,
                timestampMS: 0,
                observation: .request(RuntimeRequestObservation(
                    capability: operation.capability,
                    correlationID: correlationID,
                    outcome: .accepted
                ))
            ))
        case .rejected(let rejection):
            recordRequestRejected(operation, rejection: rejection)
        case .ignored:
            break
        }
    }

    func recordInboundResponse(_ delivery: BorrowedProtocolDelivery) {
        let capability = delivery.routingKey.capability
        guard isResponseCapability(capability), let correlationID = delivery.routingKey.correlationID else { return }
        recordResponseReceived(capability, correlationID: correlationID)
    }

    private func recordResponseReceived(_ capability: ProtocolCapability, correlationID: UUID16) {
        diagnosticsSnapshotValue.responsesReceived &+= 1
        diagnosticsSnapshotValue.pendingRequests = processor.stateInPlace().pendingCorrelations
        emit(RuntimeDiagnostic(
            kind: .responseReceived,
            detail: "correlated response received",
            sequence: 0,
            timestampMS: 0,
            observation: .request(RuntimeRequestObservation(
                capability: capability,
                correlationID: correlationID,
                outcome: .responseReceived
            ))
        ))
    }

    /// Whether an operation that was just refused fits when sends complete.
    ///
    /// Only a failed sink preflight can improve. A full object table, for
    /// example, must not starve the operations behind it.
    func fitsAfterSends(_ capability: ProtocolCapability) -> Bool {
        if actionSink.releaseBlocked && pendingReleases > 0 { return true }
        let largest = maximumOutboundActions(of: capability, queueSpace: definition.capacities.dispatch)
        guard let needed = actionSink.rejectedActionCount else { return false }
        return needed <= largest && !pendingOutboundEffects.isEmpty
    }

    func flushOfflineOperations(nowMS: UInt32, duringShutdown: Bool = false) {
        guard state == .running || duringShutdown, !offlineOperations.isEmpty, !flushingOfflineOperations else { return }
        flushingOfflineOperations = true
        defer { flushingOfflineOperations = false }
        while let operation = offlineOperations.first {
            guard remainingOutboundCapacity > 0 else { return }
            let receipt = publish(
                operation.value, nowMS: nowMS, duringModuleShutdown: duringShutdown, reservation: operation.lease
            )
            switch receipt {
            case .accepted:
                offlineOperations.removeFirst()
            case .rejected(.capacityExceeded):
                if fitsAfterSends(operation.value.capability) { return }
                offlineOperations.removeFirst()
                emit(.init(kind: .capacityExceeded, detail: "offline operation exceeds available runtime capacity"))
            case let .rejected(rejection):
                offlineOperations.removeFirst()
                emit(.init(kind: .malformedFrame, detail: "offline operation dropped during replay: \(rejection)"))
            case .ignored:
                offlineOperations.removeFirst()
            }
        }
    }
}
