// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyObjectModel
@_spi(AxolotyProtocol) import AxolotyWire

// The outbound pump: retained transport effects and their completion.
extension ProtocolExecutor {
    /// Removes the head after sending or skipping it. A recoverable send
    /// failure leaves the head and following effects queued for replay.
    private func transportEffectCompleted(_ queuedEffect: RuntimeQueuedTransportEffect, delivered: Bool) {
        pendingOutboundEffects.removeFirst()
        if queuedEffect.isPublication { outboundQueued -= 1 }
        if queuedEffect.isRelease { pendingReleases -= 1 }
        if queuedEffect.isReservedReply { pendingReservedReplies -= 1 }
        switch queuedEffect {
        case .publish, .reservedReply:
            break
        case let .typedIoPublication(_, token: typedToken):
            if typedIoState.completeTransportPublication(typedToken) {
                flushPendingIo(at: typedToken.slot, nowMS: monotonicNowMS())
            }
        case let .presencePublication(_, token, completesBatch):
            if completesBatch, let index = localPresence.firstIndex(where: { $0.pendingBatch == token }) {
                localPresence[index].pendingBatch = nil
                if delivered { localPresence[index].isAnnounced = true }
            }
        case let .externalRouteActivated(transition):
            if delivered { transportExternalRoutes.append(transition) }
        case let .externalRouteDeactivated(transition, _):
            if let index = transportExternalRoutes.firstIndex(of: transition) {
                transportExternalRoutes.remove(at: index)
            }
        }
        if presenceRefreshDeferred, state == .running, remainingOutboundCapacity > 0 {
            publishDuePresence(nowMS: presenceClock.nowMS())
        }
        flushOfflineOperations(nowMS: monotonicNowMS())
        servePublicationWaiters()
    }

    func installOutboundPump() {
        let outboundPipe = AsyncStream<Int>.makeStream(
            bufferingPolicy: .bufferingOldest(
                definition.capacities.dispatch + definition.capacities.handlersInFlight
                    + RuntimeActionSink.releaseCapacity
            )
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
        switch effect {
        case .externalRouteActivated(let transition):
            await sendExternalRouteEffect(effect, for: transition, activates: true, epoch: epoch)
            return true
        case .externalRouteDeactivated(let transition, _):
            await sendExternalRouteEffect(effect, for: transition, activates: false, epoch: epoch)
            return true
        case .publish, .reservedReply, .typedIoPublication, .presencePublication:
            break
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
                // Recovery may need to join this pump. Handle the failure
                // in a separate task so this send can return first.
                if transportNotices.append(.sendFailed(failure, epoch: epoch)) {
                    Task { [weak self] in await self?.handleOldestTransportNotice() }
                }
            }
            return false
        }
    }

    /// Applies one external IO route change and completes it, also when it fails.
    ///
    /// A peer chooses the route, so a failure here says nothing about the
    /// connection. The transport reports a lost connection through its failure
    /// handler, and the reset that follows clears every association.
    ///
    /// A refused route ends its association, so the application sees that the
    /// actor gets no values, and the same Associate can try the route again. A
    /// failed release leaves no reference, so the next activation subscribes.
    private func sendExternalRouteEffect(
        _ effect: RuntimeQueuedTransportEffect,
        for transition: OwnedExternalRouteTransition,
        activates: Bool,
        epoch: UInt64
    ) async {
        guard activates || transportExternalRoutes.contains(transition) else {
            // The activation was refused, so there is nothing to release.
            transportEffectCompleted(effect, delivered: false)
            return
        }
        do {
            try await transport.perform(effect.transportEffect(namespace: definition.namespace, profile: wireProfile))
            transportEffectCompleted(effect, delivered: true)
        } catch {
            transportEffectCompleted(effect, delivered: false)
            guard epoch == transportEpoch, !Task.isCancelled else { return }
            reportExternalRouteFailure(transition, error)
            if activates { endRefusedAssociation(transition) }
        }
    }

    private func endRefusedAssociation(_ transition: OwnedExternalRouteTransition) {
        // The peer may have ended the association and established it again since
        // then. The queued activation decides about the new one.
        let isActivatedAgain = pendingOutboundEffects.contains {
            guard case .externalRouteActivated(let later) = $0.value else { return false }
            return later == transition
        }
        guard !isActivatedAgain else { return }
        let ended = transition.route.withUnsafeBufferPointer { route in
            guard let base = route.baseAddress else { return false }
            return processor.endAssociation(
                sourceID: transition.sourceID, actorID: transition.actorID,
                externalRoute: ByteSlice(bytes: base, length: route.count)
            )
        }
        guard ended else { return }
        notifyIoObservers(
            sourceIDs: [ObjectID(uuid: transition.sourceID)], actorIDs: [ObjectID(uuid: transition.actorID)]
        )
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
            pendingReservedReplies = 0
            outboundQueued = pendingOutboundEffects.count(where: \.value.isPublication)
        }
    }

    func enqueueTransportEffects(_ effects: [RuntimeHeld<RuntimeQueuedTransportEffect>]) {
        guard !effects.isEmpty else { return }
        let releases = effects.count(where: \.value.isRelease)
        let replies = effects.count(where: \.value.isReservedReply)
        guard releases <= remainingReleaseCapacity,
              replies <= remainingReplyCapacity,
              effects.count - releases - replies <= remainingOutboundCapacity,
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
        pendingReservedReplies += replies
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
        pendingReservedReplies = 0
        enqueueTransportEffects(effects)
    }
}
