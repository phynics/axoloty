// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyObjectModel
import AxolotyWire

protocol IoExecuting: Actor {
    func publishIo<Value: IoEndpointValue>(
        _ encoded: [UInt8], representation: IoValueRepresentation, from source: IoSource<Value>, nowMS: UInt32
    ) -> IoPublicationReceipt

    func ioState<Value: IoEndpointValue>(of source: IoSource<Value>) throws(ProtocolError) -> IoAssociationState
    func ioState<Value: IoEndpointValue>(of actor: IoActor<Value>) throws(ProtocolError) -> IoAssociationState

    func ioAssociations<Value: IoEndpointValue>(
        of source: IoSource<Value>, buffering: RuntimeBufferingPolicy
    ) throws(ProtocolError) -> AsyncStream<IoAssociationState>
    func ioAssociations<Value: IoEndpointValue>(
        of actor: IoActor<Value>, buffering: RuntimeBufferingPolicy
    ) throws(ProtocolError) -> AsyncStream<IoAssociationState>
}

/// Executor-backed typed IO operations for a running host runtime.
public struct RuntimeIO: Sendable {
    private let executor: any IoExecuting

    init(executor: any IoExecuting) { self.executor = executor }

    /// Publishes one typed value from a registered source.
    /// - Parameters:
    ///   - value: The value to encode and publish.
    ///   - source: The registered source handle.
    ///   - nowMS: Optional wrapping monotonic time; the runtime clock is used when omitted.
    /// - Returns: The bounded publication admission receipt.
    ///   `.notAssociated` means that the source has no active association, or
    ///   that the runtime is not running, for example during a reconnect. The
    ///   value is not kept for later. Check ``AxolotyRuntime/state()`` to tell
    ///   the two apart. `.rejected(.malformedPayload)` means that the value
    ///   itself is wrong, and `.rejected(.invalidEndpoint)` that the handle does
    ///   not belong to this runtime.
    /// - Throws: ``AxolotyError`` when encoding fails.
    public func publish<Value: IoEndpointValue>(
        _ value: borrowing Value, from source: IoSource<Value>, nowMS: UInt32? = nil
    ) async throws -> IoPublicationReceipt {
        let representation: IoValueRepresentation
        let encoded: [UInt8]
        do {
            if let fixed = Value.fixedRepresentation {
                representation = fixed
                encoded = try encodeRuntimeIoValue(value, representation: fixed)
            } else if let json = try? encodeRuntimeIoValue(value, representation: .json) {
                representation = .json; encoded = json
            } else {
                representation = .binary
                encoded = try encodeRuntimeIoValue(value, representation: .binary)
            }
        } catch { throw AxolotyError.caught(error) }
        return await executor.publishIo(
            encoded, representation: representation, from: source, nowMS: nowMS ?? monotonicNowMS()
        )
    }

    /// Returns the current association state for a source.
    /// - Parameter source: The registered source handle.
    /// - Returns: The complete processor-owned association projection.
    /// - Throws: ``AxolotyError`` for an invalid or foreign handle.
    public func state<Value: IoEndpointValue>(of source: IoSource<Value>) async throws -> IoAssociationState {
        do { return try await executor.ioState(of: source) }
        catch { throw AxolotyError.caught(error) }
    }

    /// Returns the current association state for an actor.
    /// - Parameter actor: The registered actor handle.
    /// - Returns: The complete processor-owned association projection.
    /// - Throws: ``AxolotyError`` for an invalid or foreign handle.
    public func state<Value: IoEndpointValue>(of actor: IoActor<Value>) async throws -> IoAssociationState {
        do { return try await executor.ioState(of: actor) }
        catch { throw AxolotyError.caught(error) }
    }

    /// Creates a bounded association snapshot stream for a source.
    /// - Parameters:
    ///   - source: The registered source handle.
    ///   - buffering: The bounded stream buffering policy.
    /// - Returns: A stream beginning with the current complete snapshot.
    /// - Throws: ``AxolotyError`` when the handle or observer capacity is invalid.
    public func associations<Value: IoEndpointValue>(
        of source: IoSource<Value>, buffering: RuntimeBufferingPolicy = .coalesceLatest
    ) async throws -> AsyncStream<IoAssociationState> {
        do { return try await executor.ioAssociations(of: source, buffering: buffering) }
        catch { throw AxolotyError.caught(error) }
    }

    /// Creates a bounded association snapshot stream for an actor.
    /// - Parameters:
    ///   - actor: The registered actor handle.
    ///   - buffering: The bounded stream buffering policy.
    /// - Returns: A stream beginning with the current complete snapshot.
    /// - Throws: ``AxolotyError`` when the handle or observer capacity is invalid.
    public func associations<Value: IoEndpointValue>(
        of actor: IoActor<Value>, buffering: RuntimeBufferingPolicy = .coalesceLatest
    ) async throws -> AsyncStream<IoAssociationState> {
        do { return try await executor.ioAssociations(of: actor, buffering: buffering) }
        catch { throw AxolotyError.caught(error) }
    }
}

extension ProtocolExecutor: IoExecuting {}

extension ProtocolExecutor {
    func flushPendingIo(at slot: Int, nowMS: UInt32) {
        guard state == .running, typedIoState.isSource(at: slot) else { return }
        guard let pending = typedIoState.endpoints[slot].pending else { return }
        let registration = typedIoState.endpoints[slot].registration
        let association = processor.ioAssociationStateInPlace(forSource: registration.id.uuid)
        guard association.hasAssociations else { typedIoState.clearEndpoint(at: slot); return }
        guard !typedIoState.endpoints[slot].inFlight,
              outboundQueued < definition.capacities.dispatch else {
            if let request = typedIoState.flushRequest(at: slot, association: association) {
                scheduleIoFlush(request)
            }
            return
        }
        let plan = typedIoState.preparePendingPublication(
            at: slot, association: association, nowMS: nowMS, dispatchAvailable: true
        )
        guard case let .publish(token, sourceID, _) = plan else {
            if let request = typedIoState.flushRequest(at: slot, association: association) {
                scheduleIoFlush(request)
            }
            return
        }
        let outcome = publishTypedIo(.ioValue(sourceID: sourceID.uuid, payload: pending), token: token, nowMS: nowMS)
        if let request = typedIoState.completePendingPublication(
            token, outcome: outcome, nowMS: nowMS, association: association
        ) {
            scheduleIoFlush(request)
        }
    }

    private func scheduleIoFlush(_ request: RuntimeTypedIoState.FlushRequest) {
        guard typedIoState.flushTasks[request.slot] == nil else { return }
        let task = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(Int(request.delayMS))) }
            catch { return }
            await self?.runScheduledIoFlush(request.token)
        }
        typedIoState.installFlushTask(task, for: request)
    }

    func runScheduledIoFlush(_ token: RuntimeTypedIoState.PublicationToken) {
        guard typedIoState.takeFlushTask(for: token) else { return }
        typedIoFlushAttempts &+= 1
        flushPendingIo(at: token.slot, nowMS: monotonicNowMS())
    }

    func typedIoFlushAttemptsForTesting() -> Int { typedIoFlushAttempts }

    func clearIoTransportState() { typedIoState.clearTransportState() }

    func publishIoAdvertisements(epoch: UInt64, nowMS: UInt32) async throws(AxolotyError) {
        for endpoint in typedIoState.endpointRegistrations {
            let payload: [UInt8]
            do {
                payload = try runtimeAdvertisePayload(objectBytes: endpoint.objectBytes, profile: wireProfile)
            } catch {
                throw .caught(error)
            }
            try await publishLifecycle(
                .advertise(sourceID: definition.sourceID, payload: payload), epoch: epoch, nowMS: nowMS
            )
        }
    }

    func publishIo<Value: IoEndpointValue>(
        _ encoded: [UInt8], representation: IoValueRepresentation, from source: IoSource<Value>, nowMS: UInt32
    ) -> IoPublicationReceipt {
        // A wrong handle or representation stays wrong, so it is reported in every state.
        guard let slot = typedIoState.sourceSlot(source), let endpoint = typedIoState.endpoint(at: slot) else {
            return .rejected(.invalidEndpoint)
        }
        guard state == .running else {
            return endpoint.registration.representation == representation
                ? .notAssociated : .rejected(.malformedPayload)
        }
        let association = processor.ioAssociationStateInPlace(forSource: endpoint.registration.id.uuid)
        let plan = typedIoState.preparePublication(
            encoded, representation: representation, from: source, association: association,
            nowMS: nowMS, dispatchAvailable: outboundQueued < definition.capacities.dispatch
        )
        switch plan {
        case let .receipt(receipt):
            if receipt == .notAssociated { typedIoState.clearEndpoint(at: slot) }
            return receipt
        case let .queueLatest(token, _):
            guard let completion = typedIoState.completePublication(
                plan, outcome: nil, nowMS: nowMS, association: association
            ) else { return .rejected(.capacityExceeded) }
            if let request = completion.flushRequest { scheduleIoFlush(request) }
            _ = token
            return completion.receipt
        case let .publish(token, sourceID, payload):
            let outcome = publishTypedIo(.ioValue(sourceID: sourceID.uuid, payload: payload), token: token, nowMS: nowMS)
            guard let completion = typedIoState.completePublication(
                plan, outcome: outcome, nowMS: nowMS, association: association
            ) else { return ioPublicationReceipt(for: outcome) }
            if let request = completion.flushRequest { scheduleIoFlush(request) }
            return completion.receipt
        }
    }

    private func publishTypedIo(
        _ operation: RuntimeOperation,
        token: RuntimeTypedIoPublicationToken,
        nowMS: UInt32
    ) -> RuntimeReceipt {
        pendingTypedIoToken = token
        defer { pendingTypedIoToken = nil }
        return publish(operation, nowMS: nowMS)
    }

    func ioState<Value: IoEndpointValue>(of source: IoSource<Value>) throws(ProtocolError) -> IoAssociationState {
        guard let slot = typedIoState.sourceSlot(source), let endpoint = typedIoState.endpoint(at: slot) else {
            throw ProtocolError(.invalidEndpoint)
        }
        return processor.ioAssociationStateInPlace(forSource: endpoint.registration.id.uuid)
    }

    func ioState<Value: IoEndpointValue>(of actor: IoActor<Value>) throws(ProtocolError) -> IoAssociationState {
        guard let slot = typedIoState.actorSlot(actor), let endpoint = typedIoState.endpoint(at: slot) else {
            throw ProtocolError(.invalidEndpoint)
        }
        return processor.ioAssociationStateInPlace(forActor: endpoint.registration.id.uuid)
    }

    func ioAssociations<Value: IoEndpointValue>(
        of source: IoSource<Value>, buffering: RuntimeBufferingPolicy
    ) throws(ProtocolError) -> AsyncStream<IoAssociationState> {
        guard let slot = typedIoState.sourceSlot(source), let endpoint = typedIoState.endpoint(at: slot) else {
            throw ProtocolError(.invalidEndpoint)
        }
        let pair = AsyncStream<IoAssociationState>.makeStream(bufferingPolicy: runtimeIoBufferingPolicy(buffering))
        let snapshot = processor.ioAssociationStateInPlace(forSource: endpoint.registration.id.uuid)
        let registered = try typedIoState.addObserver(
            sourceID: endpoint.registration.id, actorID: nil, snapshot: snapshot,
            buffering: buffering, continuation: pair.continuation
        )
        pair.continuation.yield(registered.snapshot)
        pair.continuation.onTermination = { _ in Task { await self.removeIoObserver(registered.id) } }
        _ = slot
        return pair.stream
    }

    func ioAssociations<Value: IoEndpointValue>(
        of actor: IoActor<Value>, buffering: RuntimeBufferingPolicy
    ) throws(ProtocolError) -> AsyncStream<IoAssociationState> {
        guard let slot = typedIoState.actorSlot(actor), let endpoint = typedIoState.endpoint(at: slot) else {
            throw ProtocolError(.invalidEndpoint)
        }
        let pair = AsyncStream<IoAssociationState>.makeStream(bufferingPolicy: runtimeIoBufferingPolicy(buffering))
        let snapshot = processor.ioAssociationStateInPlace(forActor: endpoint.registration.id.uuid)
        let registered = try typedIoState.addObserver(
            sourceID: nil, actorID: endpoint.registration.id, snapshot: snapshot,
            buffering: buffering, continuation: pair.continuation
        )
        pair.continuation.yield(registered.snapshot)
        pair.continuation.onTermination = { _ in Task { await self.removeIoObserver(registered.id) } }
        _ = slot
        return pair.stream
    }

    func removeIoObserver(_ id: UInt64) { typedIoState.removeObserver(id) }
    func finishIoObservers() { typedIoState.finishObservers() }

    func notifyIoObservers(sourceIDs: Set<ObjectID>, actorIDs: Set<ObjectID>) {
        typedIoState.notifyObservers(
            sourceState: { id in self.processor.ioAssociationStateInPlace(forSource: id.uuid) },
            actorState: { id in self.processor.ioAssociationStateInPlace(forActor: id.uuid) },
            onStrictOverflow: { id in self.failIoObserver(id) },
            sourceIDs: sourceIDs,
            actorIDs: actorIDs
        )
    }

    func failIoObserver(_ id: UInt64) {
        emitAdmission(
            .applicationEvents,
            outcome: .dropped,
            capacity: definition.capacities.stream,
            detail: "typed IO association stream is full"
        )
        failRuntime(code: .capacityExceeded, detail: "strict typed IO association stream is full", diagnostic: .capacityExceeded)
        _ = id
    }

    func dispatchIoActorIfRegistered(_ action: OwnedProtocolAction, nowMS: UInt32, lease: RuntimeFrameLease?) {
        guard case let .deliver(delivery) = action,
              case let .ioActor(actorID) = delivery.deliveryKey,
              let routeKind = IoRouteKind(protocolClassification: delivery.routeClassification),
              let index = typedIoState.actorSlot(forID: ObjectID(uuid: actorID)),
              let handler = typedIoState.endpoints[index].registration.handler else { return }
        let generation = processor.ioAssociationStateInPlace(forActor: actorID).generation
        let context = IoDeliveryContext(
            sourceUUID: delivery.routingKey.sourceID, actorUUID: actorID, receivedAtMS: nowMS,
            associationGeneration: generation, routeKind: routeKind
        )
        let payload = delivery.payload
        guard activeHandlers < definition.capacities.handlersInFlight else {
            emitIoDiagnostic(
                "IO actor delivery dropped: handler capacity is full",
                observation: .admission(RuntimeAdmissionObservation(
                    resource: .handlers,
                    outcome: .dropped,
                    capacity: definition.capacities.handlersInFlight
                ))
            )
            return
        }
        activeHandlers += 1
        let handlerID = nextHandlerID
        nextHandlerID &+= 1
        let task = Task { [weak self] in
            defer { withExtendedLifetime(lease) {} }
            do { try await handler(payload, context) }
            catch is CancellationError { }
            catch { await self?.ioHandlerFailed(runtimeErrorDetail(error)) }
            await self?.ioHandlerFinished(handlerID)
        }
        handlerTasks[handlerID] = task
    }

    func ioHandlerFailed(_ detail: String) { emitIoDiagnostic("IO actor delivery dropped: \(detail)") }

    func ioHandlerFinished(_ handlerID: UInt64) {
        activeHandlers = max(0, activeHandlers - 1)
        handlerTasks.removeValue(forKey: handlerID)
    }

    func emitIoDiagnostic(_ detail: String, observation: RuntimeObservation? = nil) {
        emit(RuntimeDiagnostic(
            kind: .handlerFailed,
            detail: detail,
            sequence: 0,
            timestampMS: 0,
            observation: observation
        ))
    }
}

/// The receipt for the outcome of one submitted IO value.
///
/// A lifecycle rejection is `.notAssociated`: no association took the value, and
/// a later value can be published.
func ioPublicationReceipt(for outcome: RuntimeReceipt) -> IoPublicationReceipt {
    switch outcome {
    case .accepted: return .published
    case .ignored, .rejected(.notRunning), .rejected(.staleTransport): return .notAssociated
    case .rejected(.capacityExceeded): return .rejected(.capacityExceeded)
    case let .rejected(.protocol(code)), let .rejected(.malformedFrame(code)): return .rejected(code)
    case .rejected(.malformedPayload): return .rejected(.malformedPayload)
    // An operation name is a route segment.
    case .rejected(.invalidOperationName): return .rejected(.malformedFrame)
    }
}

func runtimeAdvertisePayload(
    objectBytes: BoundedIoBytes<2048>,
    profile: WireProfile,
    leaseMS: Int? = nil,
    ownerEpoch: Int? = nil,
    capacity: Int = WireBufferConfig.maxPayloadSize
) throws(ProtocolError) -> [UInt8] {
    switch profile {
    case .coaty3JSON:
        var object: [UInt8] = []
        objectBytes.withBytes { bytes in object = bytes.ownedBytes() }
        return try RuntimeWirePayload.advertiseEnvelope(object: object, profile: .coaty3JSON)
    case .axoloty1CBOR:
        // The stored metadata is sealed `coaty/3` JSON. Rebuild the fixed
        // envelope and IO schema fields as CBOR instead of transcoding raw
        // fields between profiles.
        let object = try RuntimeWirePayload.cborIoEndpointObject(storedJSON: objectBytes)
        return try RuntimeWirePayload.advertiseEnvelope(
            object: object,
            leaseMS: leaseMS,
            ownerEpoch: ownerEpoch,
            profile: .axoloty1CBOR,
            capacity: capacity
        )
    }
}

private func runtimeIoBufferingPolicy(
    _ policy: RuntimeBufferingPolicy
) -> AsyncStream<IoAssociationState>.Continuation.BufferingPolicy {
    switch policy {
    case let .failAfterDrop(capacity), let .dropNewest(capacity): return .bufferingOldest(max(1, capacity))
    case let .fail(capacity), let .dropOldest(capacity): return .bufferingNewest(max(1, capacity))
    case .coalesceLatest: return .bufferingNewest(1)
    }
}

private func encodeRuntimeIoValue<Value: IoEndpointValue>(
    _ value: borrowing Value, representation: IoValueRepresentation
) throws(IoValueError) -> [UInt8] {
    var result: [UInt8] = []
    do {
        try value.withEncodedIoPayload(representation: representation) { bytes in
            result.reserveCapacity(bytes.length)
            for index in 0..<bytes.length { result.append(bytes.byte(at: index) ?? 0) }
        }
    } catch {
        throw .invalidValue
    }
    guard result.count <= WireBufferConfig.maxPayloadSize else { throw .capacityExceeded }
    return result
}

private extension IoRouteKind {
    init?(protocolClassification: ProtocolRouteClassification) {
        switch protocolClassification {
        case .coaty: self = .coaty
        case .external: self = .external
        case .unrelated: return nil
        }
    }
}
