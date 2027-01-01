// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol

/// One publication that waits for room, and the caller that waits with it.
struct RuntimePublicationWaiter {
    enum Work {
        case publication(RuntimeOperation)
        case replacement(RuntimeReplacement)
    }

    let id: UInt64
    let work: Work
    let continuation: CheckedContinuation<RuntimeReceipt, Never>
}

// The executor owns the publications that wait for room. They are not accepted
// yet, so they hold no place in the outbound queue and no byte budget.
extension ProtocolExecutor {
    /// How long to wait before a new look at the byte budget. Its last owner can
    /// be an event reader, which does not call the executor.
    private static let budgetRetryInterval: Duration = .milliseconds(20)

    /// Publishes a one-way operation, or waits until the queue takes it.
    ///
    /// - Parameters:
    ///   - operation: The one-way operation.
    ///   - deadline: When to give up.
    /// - Returns: The receipt of the publication, or `capacityExceeded` when no
    ///   room was found in time.
    func publish(_ operation: RuntimeOperation, waitingUntil deadline: ContinuousClock.Instant) async -> RuntimeReceipt {
        await perform(.publication(operation), waitingUntil: deadline)
    }

    func perform(
        _ work: RuntimePublicationWaiter.Work, waitingUntil deadline: ContinuousClock.Instant
    ) async -> RuntimeReceipt {
        guard publicationWaiters.count < definition.capacities.dispatch else {
            return refuseWaitingPublication("too many publications wait for room")
        }
        lastPublicationWaiterID &+= 1
        let id = lastPublicationWaiterID
        var timer: Task<Void, Never>?
        defer { timer?.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                guard !Task.isCancelled else {
                    continuation.resume(returning: .rejected(.capacityExceeded))
                    return
                }
                publicationWaiters.append(RuntimePublicationWaiter(
                    id: id, work: work, continuation: continuation
                ))
                servePublicationWaiters()
                guard publicationWaiters.contains(where: { $0.id == id }) else { return }
                timer = Task { [weak self] in
                    guard (try? await Task.sleep(until: deadline, clock: .continuous)) != nil else { return }
                    await self?.endPublicationWait(id, timedOut: true)
                }
            }
        } onCancel: {
            Task { [weak self] in await self?.endPublicationWait(id, timedOut: false) }
        }
    }

    /// Publishes the waiting operations that now have room, oldest first.
    func servePublicationWaiters() {
        // A publication can fail the runtime, which calls this again.
        guard !servesPublicationWaiters else { return }
        servesPublicationWaiters = true
        defer { servesPublicationWaiters = false }
        while let waiter = publicationWaiters.first {
            guard let receipt = receiptWithoutWaiting(for: waiter.work) else { return }
            publicationWaiters.removeFirst()
            waiter.continuation.resume(returning: receipt)
        }
    }

    /// Does the work if it has room.
    ///
    /// - Returns: The receipt, or `nil` while the work has to wait.
    private func receiptWithoutWaiting(for work: RuntimePublicationWaiter.Work) -> RuntimeReceipt? {
        switch work {
        case .publication(let operation):
            return receiptWithoutWaiting(for: operation)
        case .replacement(let replacement):
            switch replace(replacement) {
            case .finished(let receipt):
                return receipt
            case .waitsForSends:
                return nil
            case .waitsForBudget:
                retryPublicationWaitersLater()
                return nil
            }
        }
    }

    private func receiptWithoutWaiting(for operation: RuntimeOperation) -> RuntimeReceipt? {
        let hasPlace = state == .reconnecting
            ? offlineOperations.count < definition.capacities.dispatch
            // An operation that was accepted earlier goes first.
            : offlineOperations.isEmpty && remainingOutboundCapacity > 0
        let isPublishable = state == .running || state == .reconnecting
        // An oversized payload gets its refusal at once.
        let isOversized = operation.payload.count > definition.capacities.protocolMaximumPayloadBytes
        if isPublishable, !isOversized {
            guard hasPlace else { return nil }
            guard outboundBudget?.admits(operation.payload.count, afterReleasing: 0, bytes: 0) != false else {
                retryPublicationWaitersLater()
                return nil
            }
        }
        let receipt = publish(operation, nowMS: monotonicNowMS())
        if receipt == .rejected(.capacityExceeded), isPublishable, !isOversized, fitsAfterSends(operation.capability) {
            return nil
        }
        return receipt
    }

    private func retryPublicationWaitersLater() {
        guard !retriesPublicationWaiters else { return }
        retriesPublicationWaiters = true
        Task { [weak self] in
            try? await Task.sleep(for: Self.budgetRetryInterval)
            await self?.retryPublicationWaiters()
        }
    }

    private func retryPublicationWaiters() {
        retriesPublicationWaiters = false
        servePublicationWaiters()
    }

    private func endPublicationWait(_ id: UInt64, timedOut: Bool) {
        guard let index = publicationWaiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = publicationWaiters.remove(at: index)
        waiter.continuation.resume(
            returning: timedOut
                ? refuseWaitingPublication("no room for a waiting publication in time") : .rejected(.capacityExceeded)
        )
        // The next one can need less room.
        if index == 0 { servePublicationWaiters() }
    }

    private func refuseWaitingPublication(_ detail: String) -> RuntimeReceipt {
        diagnosticsSnapshotValue.dispatchSaturation += 1
        emitAdmission(.dispatch, capacity: definition.capacities.dispatch, detail: detail)
        return .rejected(.capacityExceeded)
    }
}
