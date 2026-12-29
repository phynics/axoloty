// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire
import Foundation
import Synchronization

/// Why a scoped registration was retired.
enum RuntimeScopeEnd: Sendable, Equatable {
    /// The caller has what it asked for. Queued values are discarded.
    case completed
    /// The task or the request was cancelled. Queued values are discarded.
    case cancelled
    /// Admission stops; queued values stay readable.
    case deadlineExpired
    /// Admission stops; queued values stay readable.
    case disconnected
    /// A loss-sensitive observation lost a value.
    case overflowed

    var discardsQueue: Bool { self == .completed || self == .cancelled }
}

/// Outcome of one scope, written by the executor and read by the caller.
final class RuntimeScopeStatus: Sendable {
    private let state = Mutex<(end: RuntimeScopeEnd?, dropped: Int)>((nil, 0))

    var end: RuntimeScopeEnd? { state.withLock { $0.end } }
    var dropped: Int { state.withLock { $0.dropped } }

    func finish(_ end: RuntimeScopeEnd) { state.withLock { $0.end = end } }
    func recordDrop() { state.withLock { $0.dropped += 1 } }
}

/// One registration installed for the duration of a caller's scope.
struct RuntimeScope: Sendable {
    let id: UInt64
    let selector: RuntimeEventSelector
    let sink: RuntimeEventSink<RuntimeEventValue>
    let status: RuntimeScopeStatus
    let capacity: Int
    /// The request's original wire ID, or `nil` for an observation.
    let correlationID: UUID16?
    let lossSensitive: Bool
    let sources: RuntimeObservationSources
    var timer: Task<Void, Never>?
}

/// What the caller's task holds of a scope.
struct RuntimeScopeHandle: Sendable {
    let id: UInt64
    let stream: AsyncStream<RuntimeEventValue>
    let sink: RuntimeEventSink<RuntimeEventValue>
    let status: RuntimeScopeStatus
}

/// Whether one `withRunning` call owns the instance it starts.
final class RuntimeStartClaim: Sendable {
    private let claimed = Mutex(false)

    var isClaimed: Bool { claimed.withLock { $0 } }
    func claim() { claimed.withLock { $0 = true } }
}

extension ProtocolExecutor {
    /// Starts the runtime and decides ownership in the same actor turn.
    ///
    /// The caller owns an instance that was never started. A cancelled owner
    /// starts nothing.
    ///
    /// - Parameters:
    ///   - claim: Set when the caller owns the instance.
    ///   - reconnect: The owner's automatic reconnect, if any.
    /// - Returns: The start failure, if any.
    func startClaiming(
        _ claim: RuntimeStartClaim, reconnect: RuntimeAutomaticReconnect?
    ) async -> AxolotyError? {
        if state == .stopped, !hasStarted {
            claim.claim()
            automaticReconnect = reconnect
            // Read after claiming: a cancellation handler that saw no claim
            // ran before this read.
            guard !Task.isCancelled else { return nil }
        }
        return await start()
    }

    /// Installs a request scope and publishes the request in one actor turn.
    ///
    /// - Parameters:
    ///   - request: The request to publish.
    ///   - payload: The request's encoded payload.
    ///   - limit: The caller's reply limit.
    ///   - deadline: When the scope ends.
    /// - Returns: The caller's side of the scope.
    /// - Throws: ``RuntimeRequestError`` when nothing was submitted.
    func attachRequestScope<Reply: Sendable>(
        _ request: RuntimeScopedRequest<Reply>,
        payload: [UInt8],
        limit: Int,
        deadline: ContinuousClock.Instant
    ) throws(RuntimeRequestError) -> RuntimeScopeHandle {
        let maximum = definition.capacities.stream
        guard (1...maximum).contains(limit) else { throw .invalidLimit(maximum: maximum) }
        guard !Task.isCancelled else { throw .cancelled }
        let remaining = ContinuousClock.now.duration(to: deadline)
        guard remaining > .zero else { throw .deadlineExpired }

        let correlationID = makeCorrelationID()
        let handle = installScope(
            selector: .correlatedResponse(capability: request.responseCapability, correlationID: correlationID),
            capacity: maximum,
            keepNewest: false,
            correlationID: correlationID,
            lossSensitive: false
        )
        let receipt = publish(
            RuntimeOperation(
                capability: request.capability,
                sourceID: definition.sourceID,
                correlationID: correlationID,
                payload: payload,
                requestTimeoutMS: ledgerTimeoutMS(remaining),
                operationName: request.operationName
            ),
            nowMS: monotonicNowMS()
        )
        guard receipt == .accepted else {
            removeScope(handle.id)?.sink.finish()
            throw .notAdmitted(RuntimeAdmissionError(receipt: receipt))
        }
        processor.markScoped(correlationID: correlationID)
        // Publishing can fail the runtime, which already retired the scope.
        if let index = scopes.firstIndex(where: { $0.id == handle.id }) {
            let id = handle.id
            scopes[index].timer = Task { [weak self] in
                try? await ContinuousClock().sleep(until: deadline)
                guard !Task.isCancelled else { return }
                await self?.endScope(id, .deadlineExpired)
            }
        }
        return handle
    }

    /// Installs an observation scope.
    ///
    /// - Parameters:
    ///   - selector: The events to observe.
    ///   - sources: Whose events to observe.
    ///   - overflow: The buffering policy.
    /// - Returns: The caller's side of the scope.
    /// - Throws: ``RuntimeObservationError``.
    func attachObservationScope(
        _ selector: RuntimeEventSelector,
        from sources: RuntimeObservationSources,
        overflow: RuntimeObservationOverflow
    ) throws(RuntimeObservationError) -> RuntimeScopeHandle {
        guard state == .running || state == .reconnecting else {
            throw .notAdmitted(.notRunning(state))
        }
        let observations = scopes.count { $0.correlationID == nil }
        guard (1...definition.capacities.stream).contains(overflow.capacity),
              eventRegistrations.count + observations + orderedReaders.count < definition.capacities.eventStreams else {
            throw .notAdmitted(.capacityExceeded)
        }
        let lossSensitive: Bool
        if case .lossSensitive = overflow.kind { lossSensitive = true } else { lossSensitive = false }
        return installScope(
            selector: selector,
            capacity: overflow.capacity,
            keepNewest: !lossSensitive,
            correlationID: nil,
            lossSensitive: lossSensitive,
            sources: sources
        )
    }

    private func installScope(
        selector: RuntimeEventSelector,
        capacity: Int,
        keepNewest: Bool,
        correlationID: UUID16?,
        lossSensitive: Bool,
        sources: RuntimeObservationSources = .all
    ) -> RuntimeScopeHandle {
        let stream: AsyncStream<RuntimeEventValue>
        let sink: RuntimeEventSink<RuntimeEventValue>
        if definition.capacities.hosted != nil {
            let events = RuntimeHostedEvents<RuntimeEventValue>(capacity: capacity, keepNewest: keepNewest)
            stream = events.stream()
            sink = .hosted(events)
        } else {
            let pair = AsyncStream<RuntimeEventValue>.makeStream(
                bufferingPolicy: keepNewest ? .bufferingNewest(capacity) : .bufferingOldest(capacity)
            )
            stream = pair.stream
            sink = .legacy(pair.continuation)
        }
        lastScopeID &+= 1
        let status = RuntimeScopeStatus()
        scopes.append(RuntimeScope(
            id: lastScopeID, selector: selector, sink: sink, status: status, capacity: capacity,
            correlationID: correlationID, lossSensitive: lossSensitive, sources: sources
        ))
        return RuntimeScopeHandle(id: lastScopeID, stream: stream, sink: sink, status: status)
    }

    private func removeScope(_ id: UInt64) -> RuntimeScope? {
        guard let index = scopes.firstIndex(where: { $0.id == id }) else { return nil }
        return scopes.remove(at: index)
    }

    /// Retires one scope. A retired or unknown ID does nothing, so a late timer
    /// or cancellation cannot end a newer scope.
    ///
    /// - Parameters:
    ///   - id: The scope.
    ///   - end: Why it ends.
    ///   - detail: The diagnostic detail for a cancelled request.
    func endScope(_ id: UInt64, _ end: RuntimeScopeEnd, detail: String = "request cancelled") {
        guard let scope = removeScope(id) else { return }
        scope.timer?.cancel()
        scope.status.finish(end)
        if end.discardsQueue {
            scope.sink.finish()
        } else {
            scope.sink.close()
        }
        if let correlationID = scope.correlationID {
            retireScopedRequest(correlationID, end: end, detail: detail)
        }
    }

    func retireScopedRequest(_ correlationID: UUID16, end: RuntimeScopeEnd, detail: String) {
        // Retires both wire IDs of a dual Update.
        _ = processor.cancelRequest(correlationID: correlationID)
        let capability = pendingRequestCapabilities.removeValue(forKey: correlationID)
        diagnosticsSnapshotValue.pendingRequests = processor.stateInPlace().pendingCorrelations
        guard let capability, end != .completed else { return }
        let expired = end == .deadlineExpired
        if expired {
            diagnosticsSnapshotValue.expiredRequests += 1
        } else {
            diagnosticsSnapshotValue.cancelledRequests &+= 1
        }
        emit(RuntimeDiagnostic(
            kind: expired ? .requestExpired : .requestCancelled,
            detail: expired ? "request deadline expired" : detail,
            sequence: 0,
            timestampMS: 0,
            observation: .request(RuntimeRequestObservation(
                capability: capability,
                correlationID: correlationID,
                outcome: expired ? .expired : .cancelled
            ))
        ))
    }

    /// Ends every request scope after a transport reset.
    func endRequestScopes(detail: String) {
        for scope in scopes where scope.correlationID != nil {
            endScope(scope.id, .disconnected, detail: detail)
        }
    }

    /// Ends every scope when the runtime leaves service.
    func endAllScopes(detail: String) {
        for scope in scopes {
            endScope(scope.id, .disconnected, detail: detail)
        }
    }

    /// Ends the request scope that owns `correlationID`, if any.
    func endRequestScope(correlationID: UUID16, _ end: RuntimeScopeEnd) {
        guard let scope = scopes.first(where: { $0.correlationID == correlationID }) else { return }
        endScope(scope.id, end)
    }

    /// Offers one delivery to every matching scope.
    func deliverToScopes(
        _ delivery: BorrowedProtocolDelivery,
        lease: RuntimeFrameLease?,
        value makeValue: () -> RuntimeEventValue
    ) {
        let isOwn = delivery.routingKey.sourceID == definition.sourceID
        for scope in scopes where matches(scope.selector, delivery: delivery) {
            if isOwn, scope.sources == .peers { continue }
            let value = makeValue()
            let lost = scope.sink.yield(value, lease: lease, charging: scopeBudget, bytes: value.value.count)
            guard lost > 0 else { continue }
            for _ in 0..<lost {
                scope.status.recordDrop()
                diagnosticsSnapshotValue.dispatchSaturation += 1
                emitAdmission(
                    .applicationEvents,
                    outcome: .dropped,
                    capacity: scope.capacity,
                    detail: "scoped event buffer is full"
                )
            }
            if scope.lossSensitive { endScope(scope.id, .overflowed) }
        }
    }

    func makeCorrelationID() -> UUID16 {
        let uuid = UUID().uuid
        return UUID16(bytes: (
            uuid.0, uuid.1, uuid.2, uuid.3,
            uuid.4, uuid.5, uuid.6, uuid.7,
            uuid.8, uuid.9, uuid.10, uuid.11,
            uuid.12, uuid.13, uuid.14, uuid.15
        ))
    }

    /// The remaining time rounded up, so the scope's own timer normally ends it.
    private func ledgerTimeoutMS(_ remaining: Duration) -> UInt32 {
        let (seconds, attoseconds) = remaining.components
        guard seconds < Int64(Int32.max) / 1_000 else { return UInt32(Int32.max) }
        let fraction = (attoseconds + 999_999_999_999_999) / 1_000_000_000_000_000
        return UInt32(clamping: max(1, min(Int64(Int32.max), seconds * 1_000 + fraction)))
    }
}

/// Test observation of scope bookkeeping.
struct RuntimeScopeSnapshot: Sendable, Equatable {
    let scopeIDs: [UInt64]
    let retention: RuntimeFrameUsage?
}

extension ProtocolExecutor {
    func scopeSnapshot() -> RuntimeScopeSnapshot {
        RuntimeScopeSnapshot(scopeIDs: scopes.map(\.id), retention: scopeBudget?.snapshot)
    }
}

extension AxolotyRuntime {
    func scopeSnapshotForTesting() async -> RuntimeScopeSnapshot {
        await executor.scopeSnapshot()
    }

    /// Replays a timer or cancellation for a scope that may already be retired.
    func expireScopeForTesting(_ id: UInt64) async {
        await executor.endScope(id, .deadlineExpired)
    }
}
