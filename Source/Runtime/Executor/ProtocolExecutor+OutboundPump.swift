// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@_spi(AxolotyProtocol) import AxolotyWire

// The outbound pump: retained transport effects and their completion.
extension ProtocolExecutor {
    /// Removes the head after sending or skipping it. A recoverable send
    /// failure leaves the head and following effects queued for replay.
    private func transportEffectCompleted(_ queuedEffect: RuntimeQueuedTransportEffect, delivered: Bool) {
        pendingOutboundEffects.removeFirst()
        if queuedEffect.isPublication { outboundQueued -= 1 }
        if queuedEffect.isRelease { pendingReleases -= 1 }
        switch queuedEffect {
        case .publish:
            break
        case let .typedIoPublication(_, token: typedToken):
            if typedIoState.completeTransportPublication(typedToken) {
                flushPendingIo(at: typedToken.slot, nowMS: monotonicNowMS())
            }
        case let .presencePublication(_, token, completesBatch):
            if completesBatch, let index = localPresence.firstIndex(where: { $0.pendingBatch == token }) {
                localPresence[index].pendingBatch = nil
            }
        case let .externalRouteActivated(transition):
            if delivered { transportExternalRoutes.append(transition) }
        case let .externalRouteDeactivated(transition, _):
            if delivered, let index = transportExternalRoutes.firstIndex(of: transition) {
                transportExternalRoutes.remove(at: index)
            }
        }
        if presenceRefreshDeferred, state == .running, remainingOutboundCapacity > 0 {
            publishDuePresence(nowMS: presenceClock.nowMS())
        }
        flushOfflineOperations(nowMS: monotonicNowMS())
    }

    func installOutboundPump() {
        let outboundPipe = AsyncStream<Int>.makeStream(
            bufferingPolicy: .bufferingOldest(definition.capacities.dispatch + RuntimeActionSink.releaseCapacity)
        )
        outboundContinuation = outboundPipe.continuation
        let epoch = transportEpoch
        outboundTask = Task { [weak self, stream = outboundPipe.stream] in
            // Queue only work counts. The actor's FIFO is the sole effect
            // owner, so sending a replay batch never pins its completed prefix.
            for await count in stream {
                for _ in 0..<count {
                    guard !Task.isCancelled, await self?.sendOutboundEffect(epoch: epoch) == true else { return }
                }
            }
        }
    }

    private func sendOutboundEffect(epoch: UInt64) async -> Bool {
        guard !Task.isCancelled, let effect = pendingOutboundEffects.first?.value else { return false }
        if case let .presencePublication(_, token, _) = effect,
           state != .running || token.transportEpoch != transportEpoch
            || !localPresence.contains(where: { $0.pendingBatch == token }) {
            transportEffectCompleted(effect, delivered: false)
            return true
        }
        do {
            try await transport.perform(effect.transportEffect(
                namespace: definition.namespace, profile: wireProfile,
                maximumPayloadBytes: definition.capacities.protocolMaximumPayloadBytes
            ))
            transportEffectCompleted(effect, delivered: true)
            return true
        } catch {
            if state == .stopping, !shutdownDeadlinePassed {
                transportEffectCompleted(effect, delivered: false)
                emitTransportFailure(error)
                return true
            }
            if epoch == transportEpoch, !Task.isCancelled {
                let failure = RuntimeTransportFailure(code: .brokerUnavailable, detail: runtimeErrorDetail(error))
                // Recovery may need to join this pump. Report the failure
                // from a separate task so this send can return first.
                Task { [weak self] in await self?.outboundPumpFailed(failure, epoch: epoch) }
            }
            return false
        }
    }

    private func outboundPumpFailed(_ failure: RuntimeTransportFailure, epoch: UInt64) async {
        guard epoch == transportEpoch else { return }
        await transportFailed(failure)
    }

    func finishOutboundPump(cancel: Bool = false) {
        outboundContinuation?.finish()
        outboundContinuation = nil
        if cancel { outboundTask?.cancel() }
    }

    func joinOutboundPump(epoch: UInt64) async {
        await outboundTask?.value
        guard epoch == transportEpoch else { return }
        outboundTask = nil
        if state == .reconnecting {
            // Only prune once no send can still acknowledge the queue head.
            // Never let an uncertain request consume capacity until reconnect.
            pendingOutboundEffects.removeAll { !$0.value.isReplayable }
            pendingReleases = 0
            outboundQueued = pendingOutboundEffects.count(where: \.value.isPublication)
        }
    }

    func enqueueTransportEffects(_ effects: [RuntimeHeld<RuntimeQueuedTransportEffect>]) {
        guard !effects.isEmpty else { return }
        let releases = effects.count(where: \.value.isRelease)
        guard releases <= remainingReleaseCapacity,
              effects.count - releases <= remainingOutboundCapacity,
              case .enqueued? = outboundContinuation?.yield(effects.count) else {
            // A preflighted action batch fits both the retained queue and the
            // pump. Fail if a caller violates that admission contract.
            diagnosticsSnapshotValue.dispatchSaturation += 1
            emitAdmission(
                .dispatch,
                capacity: definition.capacities.dispatch,
                detail: "outbound dispatch queue is full"
            )
            failRuntime(
                code: .capacityExceeded,
                detail: "outbound dispatch queue is full",
                diagnostic: .capacityExceeded
            )
            return
        }
        pendingOutboundEffects.append(contentsOf: effects)
        pendingReleases += releases
        outboundQueued += effects.count(where: \.value.isPublication)
    }

    /// Re-enqueues effects that were queued-but-unsent when the transport
    /// last failed, in publication order, after a successful reconnect.
    /// Called before `flushOfflineOperations(nowMS:)` so already-accepted
    /// work is replayed ahead of operations accepted while reconnecting.
    ///
    /// Request publications are never replayed. Reconnect discards the
    /// pending-correlation ledger, so replaying a request would either create
    /// an untracked command or make a late response ambiguous. One-way
    /// publications remain safe to replay. Managed presence re-announces at
    /// its next phase in the new epoch.
    func replayQueuedOutboundEffects() {
        guard !pendingOutboundEffects.isEmpty else { return }
        let effects = pendingOutboundEffects.filter { $0.value.isReplayable }
        pendingOutboundEffects.removeAll(keepingCapacity: true)
        outboundQueued = 0
        pendingReleases = 0
        enqueueTransportEffects(effects)
    }
}
