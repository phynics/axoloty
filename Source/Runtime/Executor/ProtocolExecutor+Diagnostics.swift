// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@_spi(AxolotyProtocol) import AxolotyWire

// Diagnostics, observations and terminal failure.
extension ProtocolExecutor {
    func diagnostics() -> AsyncStream<RuntimeDiagnostic> { diagnosticStream }

    func diagnosticsSnapshot() -> RuntimeDiagnostics {
        var snapshot = diagnosticsSnapshotValue
        let transport = transportDiagnostics.snapshot()
        snapshot.ingressRetention = ingressBudget?.snapshot
        snapshot.outboundRetention = outboundBudget?.snapshot
        snapshot.eventRetention = eventBudget?.snapshot
        snapshot.receivedFrames = transport.receivedFrames
        snapshot.publishedFrames = transport.publishedFrames
        snapshot.possiblyLostFrames = transport.possiblyLostFrames
        snapshot.receiveDrops = transport.receiveDrops
        snapshot.oversizedSamples = transport.oversizedSamples
        snapshot.sessionOpens = transport.sessionOpens
        snapshot.sessionFailures = transport.sessionFailures
        snapshot.transportReconnects = transport.reconnects
        snapshot.activeExternalSubscriptions = transport.activeExternalSubscriptions
        let processorState = processor.stateInPlace()
        snapshot.pendingRequests = processorState.pendingCorrelations
        snapshot.activeObjects = processorState.activeObjects
        if snapshot.lastPresence == nil {
            snapshot.presenceGeneration = processorState.generation
        }
        snapshot.diagnosticSequence = diagnosticSequence
        snapshot.diagnosticCapacity = definition.capacities.stream
        return snapshot
    }

    func terminalFailure() -> (AxolotyError.RuntimeErrorCode, String)? { terminalFailureValue }

    func recordOutboundPressure(_ rejection: RuntimeRetentionRejection) {
        if case .size = rejection {
            emit(.init(kind: .capacityExceeded, detail: rejection.detail))
            return
        }
        diagnosticsSnapshotValue.dispatchSaturation += 1
        emitAdmission(.dispatch, capacity: rejection.capacity, detail: rejection.detail)
    }

    func emitTransportFailure(_ error: any Error) {
        emitTransportFailure(code: .brokerUnavailable, detail: runtimeErrorDetail(error))
    }

    /// Reports an external IO route failure, at most one every ten seconds.
    ///
    /// Peers choose the routes and how often they change. The limit keeps room
    /// for other values in the bounded diagnostic stream. Each report counts
    /// the failures that were not reported before it.
    func reportExternalRouteFailure(_ transition: OwnedExternalRouteTransition, _ error: any Error) {
        let nowMS = presenceClock.nowMS()
        if let reportedMS = externalRouteFailureReportMS, nowMS < reportedMS + 10_000 {
            unreportedExternalRouteFailures += 1
            return
        }
        externalRouteFailureReportMS = nowMS
        let unreported = unreportedExternalRouteFailures
        unreportedExternalRouteFailures = 0
        var code = AxolotyError.RuntimeErrorCode.subscriptionFailed
        if case .runtime(let runtimeCode, _)? = error as? AxolotyError { code = runtimeCode }
        emitTransportFailure(
            code: code,
            detail: "external IO route \(String(decoding: transition.route, as: UTF8.self)) failed: "
                + runtimeErrorDetail(error)
                + (unreported > 0 ? " (\(unreported) earlier route failures were not reported)" : "")
        )
    }

    private func emitTransportFailure(code: AxolotyError.RuntimeErrorCode, detail: String) {
        emit(RuntimeDiagnostic(
            kind: .transportFailed,
            detail: detail,
            sequence: 0,
            timestampMS: 0,
            observation: .transportFailure(RuntimeTransportObservation(
                code: code,
                detail: detail
            ))
        ))
    }

    /// Names the possible loss that no diagnostic has reported yet.
    private func takePossibleLossDetail() -> String {
        let total = transportDiagnostics.snapshot().possiblyLostFrames
        let count = total - reportedPossibleLoss
        reportedPossibleLoss = total
        return count > 0 ? " (up to \(count) sent messages may be lost)" : ""
    }

    func transportFailed(_ failure: RuntimeTransportFailure) async {
        diagnosticsSnapshotValue.transportFailures += 1
        guard state == .running || state == .reconnecting || state == .starting else { return }
        emitTransportFailure(code: failure.code, detail: failure.detail + takePossibleLossDetail())
        // Established-connection loss is recoverable transport state, not a
        // terminal runtime failure.  Leave the executor in an explicit
        // reconnecting state so the caller can restore the network path and
        // invoke `reconnect()` without losing the immutable definition.
        guard state == .running else {
            sessionLost = true
            return
        }
        transition(to: .reconnecting)
        transportEpoch &+= 1
        let epoch = transportEpoch
        suspendTransport(.transportFailure)
        await stopPresenceTimer(epoch: epoch)
        guard reconnectAttemptIsCurrent(epoch) else { return }
        await cancelAndDrainIngressPump()
        guard reconnectAttemptIsCurrent(epoch) else { return }
        await joinOutboundPump(epoch: epoch)
    }

    func failRuntime(
        code: AxolotyError.RuntimeErrorCode,
        detail: String,
        diagnostic: RuntimeDiagnostic.Kind,
        observation: RuntimeObservation? = nil
    ) {
        if terminalFailureValue == nil {
            terminalFailureValue = (code, detail)
        }
        emit(RuntimeDiagnostic(
            kind: diagnostic,
            detail: detail,
            sequence: 0,
            timestampMS: 0,
            observation: observation
        ))
        guard state != .stopping, state != .stopped, state != .closed else { return }
        transition(to: .failed)
        endAllScopes(detail: "request cancelled by runtime failure")
        signalTermination()
        transportEpoch &+= 1
        transportCallbackEpoch = nil
        presenceTask?.cancel()
        cancelIngressPump()
        // Teardown joins the pump after the current actor turn has enqueued
        // any effects from the accepted batch that caused the failure.
        guard !failureTeardownScheduled else { return }
        failureTeardownScheduled = true
        Task { [weak self] in
            await self?.stop()
        }
    }

    func emitAdmission(
        _ resource: RuntimeAdmissionResource,
        outcome: RuntimeAdmissionOutcome = .rejected,
        capacity: Int,
        detail: String
    ) {
        emit(RuntimeDiagnostic(
            kind: .capacityExceeded,
            detail: detail,
            sequence: 0,
            timestampMS: 0,
            observation: .admission(RuntimeAdmissionObservation(
                resource: resource,
                outcome: outcome,
                capacity: capacity
            ))
        ))
    }

    func emit(_ diagnostic: RuntimeDiagnostic) {
        diagnosticSequence &+= 1
        let owned = RuntimeDiagnostic(
            kind: diagnostic.kind,
            detail: diagnostic.detail,
            sequence: diagnosticSequence,
            timestampMS: monotonicNowMS(),
            observation: diagnostic.observation
        )
        diagnosticsSnapshotValue.diagnosticSequence = diagnosticSequence
        diagnosticsSnapshotValue.diagnosticsEmitted &+= 1
        let result = diagnosticContinuation.yield(owned)
        switch result {
        case .enqueued:
            break
        case .dropped:
            diagnosticsSnapshotValue.diagnosticsDropped &+= 1
        case .terminated:
            break
        @unknown default:
            break
        }
    }

    /// Appends one copied action for ``conformanceObservation()``, bounded by
    /// `definition.capacities.dispatch` so a production runtime that never
    /// drains the conformance SPI cannot grow this buffer without bound.
    func recordConformanceAction(_ action: OwnedProtocolAction) {
        if conformanceActions.count >= definition.capacities.dispatch {
            conformanceActions.removeFirst()
        }
        conformanceActions.append(action)
    }
}

// The lifecycle state as a stream, and the start that sets the reconnect policy.
extension ProtocolExecutor {
    /// Starts the runtime with an automatic reconnect of its own.
    ///
    /// - Parameter reconnect: The automatic reconnect, if any. A runtime that
    ///   was started before keeps the one it has.
    /// - Returns: The start failure, if any.
    func start(reconnect: RuntimeAutomaticReconnect?) async -> AxolotyError? {
        if state == .stopped, !hasStarted { automaticReconnect = reconnect }
        return await start()
    }

    /// A new stream of the lifecycle state, which starts with the present one.
    func states() -> AsyncStream<RuntimeState> {
        let (stream, continuation) = AsyncStream<RuntimeState>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let present = runtimeState()
        continuation.yield(present)
        guard present == .initialized || terminationState() == nil else {
            continuation.finish()
            return stream
        }
        lastStateStreamID &+= 1
        let id = lastStateStreamID
        stateStreams[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeStateStream(id) }
        }
        return stream
    }

    private func removeStateStream(_ id: UInt64) {
        stateStreams.removeValue(forKey: id)
    }

    /// A terminal state ends the streams. A later stop or close of a failed
    /// runtime would otherwise replace the failure before a slow reader saw it.
    func reportStateToReaders() {
        guard !stateStreams.isEmpty else { return }
        let present = runtimeState()
        for stream in stateStreams.values { stream.yield(present) }
        guard terminationState() != nil else { return }
        let ended = stateStreams.values
        stateStreams.removeAll()
        for stream in ended { stream.finish() }
    }
}
