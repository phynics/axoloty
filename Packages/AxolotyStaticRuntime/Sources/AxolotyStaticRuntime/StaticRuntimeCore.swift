// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire

struct StaticIoReceiveContext {
    let receivedAtMS: UInt32
    let associationGeneration: UInt32
}

// swiftlint:disable type_body_length
/// Shared synchronous runtime storage and dispatch core for both the frozen
/// two-parameter `StaticRuntime` and the separated-capacity
/// `StaticFramedRuntime`.
struct StaticRuntimeCore<
    let capacity: Int,
    let frameCapacity: Int,
    let ioValueCapacity: Int
>: ~Copyable {
    let registryID: ObjectID
    var processor: ProtocolProcessor<capacity>
    var subscriptions: ProtocolSubscriptionRegistry<capacity>
    // One triggering frame plus a removal and possible deactivation per row.
    var sink: InlineOwnedActionStorage<capacity, frameCapacity, capacity, 1>
    let routeClassifier: ExactProtocolRouteClassifier
    let presencePolicy: ProtocolPresencePolicy
    let wireProfile: WireProfile
    var ioRegistry: StaticIoEndpointRegistry<capacity, ioValueCapacity>
    var receiveContext: StaticIoReceiveContext?

    init(
        registryID: ObjectID,
        capabilities: ProtocolCapabilities,
        maximumObjects: Int,
        maximumPendingCorrelations: Int,
        wireCodec: WireCodec,
        routeClassifier: ExactProtocolRouteClassifier,
        presencePolicy: ProtocolPresencePolicy
    ) {
        self.registryID = registryID
        self.routeClassifier = routeClassifier
        self.presencePolicy = presencePolicy
        self.wireProfile = wireCodec.profile
        do {
            self.processor = try ProtocolProcessor<capacity>(
                capabilities: capabilities,
                wireCodec: wireCodec,
                maximumPayloadBytes: frameCapacity,
                maximumObjects: maximumObjects,
                maximumPendingCorrelations: maximumPendingCorrelations,
                presencePolicy: presencePolicy
            )
        } catch {
            // Unreachable: public initializers validate enabled presence on
            // non-axoloty/1 before constructing StaticRuntimeCore.
            preconditionFailure("unreachable: invalid presence composition (\(error))")
        }
        self.subscriptions = ProtocolSubscriptionRegistry<capacity>()
        self.sink = InlineOwnedActionStorage<capacity, frameCapacity, capacity, 1>()
        self.ioRegistry = StaticIoEndpointRegistry()
        self.receiveContext = nil
    }

    var state: ProtocolStateSnapshot { processor.state }
    var actionCount: Int { sink.count }

    borrowing func copyState(into projection: inout ProtocolFixedStateSnapshot<capacity>) {
        processor.copyState(into: &projection)
    }

    mutating func register(
        selector: ProtocolSubscriptionSelector,
        key: ByteSlice?,
        handler: ProtocolHandlerEntry
    ) throws(ProtocolError) -> ProtocolSubscriptionToken {
        try subscriptions.register(selector: selector, key: key, handler: handler)
    }

    mutating func unregister(_ token: ProtocolSubscriptionToken) -> ProtocolUnregisterOutcome {
        subscriptions.unregister(token)
    }

    mutating func send(
        _ operation: ProtocolLocalOperation,
        nowMS: UInt32
    ) -> ProtocolProcessOutcome {
        guard sink.count == 0 else { return .rejected(.capacityExceeded) }
        sink.removeAll()
        let outcome = processor.processOutbound(operation, nowMS: nowMS, classifier: routeClassifier, sink: &sink)
        if case .rejected = outcome { sink.removeAll() }
        return outcome
    }

    mutating func send<Classifier: ProtocolRouteClassifier>(
        _ operation: ProtocolLocalOperation,
        nowMS: UInt32,
        classifier: Classifier
    ) -> ProtocolProcessOutcome {
        guard sink.count == 0 else { return .rejected(.capacityExceeded) }
        sink.removeAll()
        let outcome = processor.processOutbound(operation, nowMS: nowMS, classifier: classifier, sink: &sink)
        if case .rejected = outcome { sink.removeAll() }
        return outcome
    }

    mutating func receive(
        _ frame: BorrowedProtocolFrame,
        nowMS: UInt32
    ) -> ProtocolProcessOutcome {
        receive(frame, nowMS: nowMS, classifier: routeClassifier)
    }

    mutating func receive(
        topic: ByteSlice,
        payload: ByteSlice,
        nowMS: UInt32
    ) -> ProtocolProcessOutcome {
        if let budget = processor.routeBudget, topic.length > budget.maximumBytes || payload.length > frameCapacity {
            return .rejected(.capacityExceeded)
        }
        var result: ProtocolProcessOutcome = .rejected(.malformedFrame)
        topic.withBytes { pointer, length in
            payload.withBytes { payloadPointer, payloadLength in
                let view = TopicView(topicBytes: pointer.assumingMemoryBound(to: UInt8.self), length: length)
                do throws(ProtocolError) {
                    let frame = try BorrowedProtocolFrame(
                        topic: view,
                        payload: ByteSlice(bytes: payloadPointer.assumingMemoryBound(to: UInt8.self), length: payloadLength)
                    )
                    result = self.receive(frame, nowMS: nowMS)
                } catch {
                    result = .rejected(error.code)
                }
            }
        }
        return result
    }

    mutating func receive<Classifier: ProtocolRouteClassifier>(
        _ frame: BorrowedProtocolFrame,
        nowMS: UInt32,
        classifier: Classifier
    ) -> ProtocolProcessOutcome {
        receiveInput(.profile(frame), nowMS: nowMS, classifier: classifier)
    }

    mutating func receive(
        externalRoute: ByteSlice,
        payload: ByteSlice,
        nowMS: UInt32,
        maximumTopicLength: Int
    ) -> ProtocolProcessOutcome {
        receive(
            externalRoute: externalRoute,
            payload: payload,
            nowMS: nowMS,
            classifier: routeClassifier,
            maximumTopicLength: maximumTopicLength
        )
    }

    mutating func receive<Classifier: ProtocolRouteClassifier>(
        externalRoute: ByteSlice,
        payload: ByteSlice,
        nowMS: UInt32,
        classifier: Classifier,
        maximumTopicLength: Int
    ) -> ProtocolProcessOutcome {
        receiveInput(
            .externalIo(route: externalRoute, payload: payload),
            nowMS: nowMS,
            classifier: classifier,
            maximumTopicLength: maximumTopicLength
        )
    }

    private mutating func receiveInput<Classifier: ProtocolRouteClassifier>(
        _ input: BorrowedProtocolInput,
        nowMS: UInt32,
        classifier: Classifier,
        maximumTopicLength: Int = WireBufferConfig.maxTopicLength
    ) -> ProtocolProcessOutcome {
        guard sink.count == 0 else { return .rejected(.capacityExceeded) }
        sink.removeAll()
        let outcome = processor.processInbound(
            input,
            nowMS: nowMS,
            classifier: classifier,
            maximumTopicLength: maximumTopicLength,
            sink: &sink
        )
        if case .rejected = outcome { sink.removeAll() }
        if case .accepted = outcome {
            receiveContext = StaticIoReceiveContext(
                receivedAtMS: nowMS,
                associationGeneration: processor.state.generation
            )
        }
        return outcome
    }

    mutating func expire(nowMS: UInt32) -> Bool {
        processor.expire(nowMS: nowMS)
    }

    mutating func cancel(correlationID: UUID16) -> Bool {
        processor.cancel(correlationID: correlationID)
    }

    mutating func expirePresence(nowMS: UInt32) -> (sourceID: UUID16, objectID: UUID16)? {
        guard let expired = processor.expirePresence(nowMS: nowMS) else { return nil }
        if let slot = ioRegistry.sourceSlot(forID: ObjectID(uuid: expired.sourceID)) {
            ioRegistry.clearSourceTransportState(at: slot)
        }
        return expired
    }

    mutating func suspendPresence() {
        guard presencePolicy == .enabled else { return }
        processor.suspendPresence()
        sink.removeAll()
        ioRegistry.clearAllTransportState()
        receiveContext = nil
    }

    mutating func resumePresence(nowMS: UInt32) {
        guard presencePolicy == .enabled else { return }
        processor.resumePresence(nowMS: nowMS)
    }

    mutating func resetTransport() {
        processor.resetTransport()
        sink.removeAll()
        ioRegistry.clearAllTransportState()
        receiveContext = nil
    }

    borrowing func copyActorRoute(
        actorId: UUID16,
        to output: UnsafeMutablePointer<UInt8>,
        capacity outputCapacity: Int
    ) -> Int? {
        processor.copyActorRoute(actorId: actorId, to: output, capacity: outputCapacity)
    }

    @discardableResult
    mutating func drain(_ body: (BorrowedProtocolAction) -> Void) -> Int {
        let count = sink.count
        var cleanupSources = InlineArray<capacity, Bool>(repeating: false)
        for index in 0..<count {
            _ = sink.visitInPlace(at: index) { action in
                body(action)
                switch action {
                case .deliver(let delivery):
                    _ = subscriptions.dispatch(action)
                    dispatchStaticIoDelivery(
                        delivery,
                        registry: ioRegistry,
                        receiveContext: receiveContext
                    )
                case .associationChanged(let transition):
                    // A Deadvertise that removes an association endpoint also
                    // reports the released slots, but its delivery is that
                    // Deadvertise frame. Only an Associate is an Association
                    // event; dispatch the synthesized release to the
                    // source-state cleanup below, never a second time to
                    // Deadvertise subscribers. An Associate that this runtime
                    // sends is dispatched here only: subscribers never see
                    // publications, and the echo of a broker is ignored.
                    if transition.delivery.routingKey.capability == .associate {
                        _ = subscriptions.dispatch(action)
                    }
                    let sourceID = transition.sourceID
                    if let slot = ioRegistry.sourceSlot(forID: ObjectID(uuid: sourceID)) {
                        cleanupSources[slot] = true
                    }
                case .publish, .externalRouteActivated, .externalRouteDeactivated:
                    break
                }
            }
        }
        finishDrain(cleanupSources)
        return count
    }

    // Keep the endpoint cleanup temporaries off the stack during dispatch.
    @inline(never)
    private mutating func finishDrain(_ cleanupSources: borrowing InlineArray<capacity, Bool>) {
        for slot in 0..<capacity where cleanupSources[slot] {
            guard let record = ioRegistry.endpoint(at: slot),
                  !processor.ioAssociationState(forSource: record.id.uuid).hasAssociations else {
                continue
            }
            ioRegistry.clearSourceTransportState(at: slot)
        }
        sink.removeAll()
        ioRegistry.clearInFlight()
        receiveContext = nil
    }

    // MARK: - Typed IO

    mutating func publishIoValue<Value: IoEndpointValue>(
        _ value: borrowing Value,
        from source: IoSource<Value>,
        nowMS: UInt32
    ) -> IoPublicationReceipt {
        guard let slot = ioRegistry.sourceSlot(for: source, registryID: registryID),
              let record = ioRegistry.endpoint(at: slot) else {
            return .rejected(.invalidEndpoint)
        }
        let encoded: BoundedIoBytes<ioValueCapacity>
        do throws(ProtocolError) {
            encoded = try encodeIoValue(value, representation: record.representation)
        } catch {
            return .rejected(error.code)
        }

        let association = processor.ioAssociationState(forSource: record.id.uuid)
        guard association.hasAssociations else {
            ioRegistry.clearSourceTransportState(at: slot)
            return .notAssociated
        }
        let decision = record.machine.decision(
            policy: record.publication,
            association: association,
            nowMS: nowMS
        )
        switch decision {
        case .notAssociated:
            ioRegistry.clearSourceTransportState(at: slot)
            return .notAssociated
        case .throttled:
            return .throttled
        case .replaceLatest:
            ioRegistry.replacePending(at: slot, with: encoded)
            return .queuedLatest
        case .emitCurrent:
            if sink.count != 0 || record.inFlight {
                if case .latest = record.publication {
                    ioRegistry.replacePending(at: slot, with: encoded)
                    return .queuedLatest
                }
                return .rejected(.capacityExceeded)
            }
            let outcome = encoded.withBytes { bytes in
                send(.ioValue(sourceID: record.id.uuid, payload: bytes), nowMS: nowMS)
            }
            switch outcome {
            case .accepted:
                ioRegistry.commitEmission(at: slot, nowMS: nowMS)
                return .published
            case .ignored:
                ioRegistry.clearSourceTransportState(at: slot)
                return .notAssociated
            case .rejected(let code):
                if code == .capacityExceeded, case .latest = record.publication {
                    ioRegistry.replacePending(at: slot, with: encoded)
                    return .queuedLatest
                }
                return .rejected(code)
            }
        }
    }

    borrowing func ioAssociationState<Value: IoEndpointValue>(
        of source: IoSource<Value>
    ) throws(ProtocolError) -> IoAssociationState {
        guard let slot = ioRegistry.sourceSlot(for: source, registryID: registryID),
              let record = ioRegistry.endpoint(at: slot) else {
            throw ProtocolError(.invalidEndpoint)
        }
        return processor.ioAssociationState(forSource: record.id.uuid)
    }

    borrowing func ioAssociationState<Value: IoEndpointValue>(
        of actor: IoActor<Value>
    ) throws(ProtocolError) -> IoAssociationState {
        guard let slot = ioRegistry.actorSlot(for: actor, registryID: registryID),
              let record = ioRegistry.endpoint(at: slot) else {
            throw ProtocolError(.invalidEndpoint)
        }
        return processor.ioAssociationState(forActor: record.id.uuid)
    }

    borrowing func visitIoAssociationState<Value: IoEndpointValue>(
        of source: IoSource<Value>,
        after generation: UInt32,
        _ body: (borrowing IoAssociationState) -> Void
    ) throws(ProtocolError) -> Bool {
        let state = try ioAssociationState(of: source)
        guard state.generation != generation else { return false }
        body(state)
        return true
    }

    borrowing func visitIoAssociationState<Value: IoEndpointValue>(
        of actor: IoActor<Value>,
        after generation: UInt32,
        _ body: (borrowing IoAssociationState) -> Void
    ) throws(ProtocolError) -> Bool {
        let state = try ioAssociationState(of: actor)
        guard state.generation != generation else { return false }
        body(state)
        return true
    }

    @discardableResult
    mutating func flushIo(nowMS: UInt32) -> Int {
        var emitted = 0
        for slot in 0..<capacity {
            guard let record = ioRegistry.endpoint(at: slot),
                  record.role == .source,
                  let pending = ioRegistry.pending(at: slot) else { continue }
            let association = processor.ioAssociationState(forSource: record.id.uuid)
            guard association.hasAssociations else {
                ioRegistry.clearSourceTransportState(at: slot)
                continue
            }
            switch record.machine.decision(
                policy: record.publication,
                association: association,
                nowMS: nowMS
            ) {
            case .notAssociated:
                ioRegistry.clearSourceTransportState(at: slot)
            case .throttled, .replaceLatest:
                continue
            case .emitCurrent:
                guard !record.inFlight, sink.count == 0 else {
                    return emitted
                }
                let outcome = pending.withBytes { bytes in
                    send(.ioValue(sourceID: record.id.uuid, payload: bytes), nowMS: nowMS)
                }
                switch outcome {
                case .accepted:
                    ioRegistry.commitEmission(at: slot, nowMS: nowMS)
                    emitted += 1
                case .ignored:
                    ioRegistry.clearSourceTransportState(at: slot)
                case .rejected:
                    return emitted
                }
            }
        }
        return emitted
    }

    private borrowing func requireIoRegistrationSupport() throws(ProtocolError) {
        // Endpoint snapshots and their Advertise envelopes require coaty/3.
        guard wireProfile == .coaty3JSON else {
            throw ProtocolError(.unsupportedCapability)
        }
    }

    mutating func registerIoSource<Value: IoValue>(
        metadata: consuming Object<IoSourceMetadata>,
        as valueType: Value.Type,
        publication: IoPublicationPolicy
    ) throws(ProtocolError) -> IoSource<Value> {
        try requireIoRegistrationSupport()
        _ = valueType
        let definition = try BoundedIoSourceEndpointDefinition<ioValueCapacity>(
            metadata: metadata,
            representation: Value.representation,
            publication: publication
        )
        let registration = try registerSource(definition)
        return IoSource(
            registryID: registryID,
            slot: UInt16(registration.slot),
            generation: registration.generation,
            id: registration.id,
            representation: registration.representation
        )
    }

    mutating func registerDynamicIoSource(
        metadata: consuming Object<IoSourceMetadata>,
        representation: IoValueRepresentation,
        publication: IoPublicationPolicy
    ) throws(ProtocolError) -> IoSource<DynamicIoValue> {
        try requireIoRegistrationSupport()
        let definition = try BoundedIoSourceEndpointDefinition<ioValueCapacity>(
            metadata: metadata,
            representation: representation,
            publication: publication
        )
        let registration = try registerSource(definition)
        return IoSource(
            registryID: registryID,
            slot: UInt16(registration.slot),
            generation: registration.generation,
            id: registration.id,
            representation: registration.representation
        )
    }

    mutating func registerIoActor<Handler: StaticIoActorHandler>(
        metadata: consuming Object<IoActorMetadata>,
        handler: StaticIoHandler<Handler>,
        recommendedUpdateRateMS: UInt32?
    ) throws(ProtocolError) -> IoActor<Handler.Value> {
        try requireIoRegistrationSupport()
        guard let representation = Handler.Value.fixedRepresentation else {
            throw ProtocolError(.invalidEndpoint)
        }
        let definition = try BoundedIoActorEndpointDefinition<ioValueCapacity>(
            metadata: metadata,
            representation: representation,
            recommendedUpdateRateMS: recommendedUpdateRateMS
        )
        let registration = try registerActor(definition, handler: handler)
        return IoActor(
            registryID: registryID,
            slot: UInt16(registration.slot),
            generation: registration.generation,
            id: registration.id,
            representation: registration.representation
        )
    }

    mutating func registerDynamicIoActor<Handler: StaticIoActorHandler>(
        metadata: consuming Object<IoActorMetadata>,
        representation: IoValueRepresentation,
        handler: StaticIoHandler<Handler>,
        recommendedUpdateRateMS: UInt32?
    ) throws(ProtocolError) -> IoActor<DynamicIoValue> where Handler.Value == DynamicIoValue {
        try requireIoRegistrationSupport()
        let definition = try BoundedIoActorEndpointDefinition<ioValueCapacity>(
            metadata: metadata,
            representation: representation,
            recommendedUpdateRateMS: recommendedUpdateRateMS
        )
        let registration = try registerActor(definition, handler: handler)
        return IoActor(
            registryID: registryID,
            slot: UInt16(registration.slot),
            generation: registration.generation,
            id: registration.id,
            representation: registration.representation
        )
    }

    private mutating func registerSource(
        _ definition: consuming BoundedIoSourceEndpointDefinition<ioValueCapacity>
    ) throws(ProtocolError) -> (slot: Int, generation: UInt32, id: ObjectID, representation: IoValueRepresentation) {
        guard sink.count == 0, receiveContext == nil else {
            throw ProtocolError(.capacityExceeded)
        }
        guard let slot = ioRegistry.firstFreeSlot() else {
            throw ProtocolError(.capacityExceeded)
        }
        guard !ioRegistry.contains(id: definition.id),
              let generation = ioRegistry.generation(at: slot) else {
            throw ProtocolError(.invalidEndpoint)
        }
        let objectBytes = try copyEndpointBytes(from: definition)
        let endpointID = definition.id
        let representation = definition.representation
        let publication = definition.publication
        try submitIoEndpointAdvertise(objectBytes: objectBytes)
        ioRegistry.commitSource(
            at: slot,
            id: endpointID,
            generation: generation,
            representation: representation,
            objectBytes: objectBytes,
            publication: publication
        )
        return (slot, generation, endpointID, representation)
    }

    private mutating func registerActor<Handler: StaticIoActorHandler>(
        _ definition: consuming BoundedIoActorEndpointDefinition<ioValueCapacity>,
        handler: StaticIoHandler<Handler>
    ) throws(ProtocolError) -> (slot: Int, generation: UInt32, id: ObjectID, representation: IoValueRepresentation) {
        guard sink.count == 0, receiveContext == nil else {
            throw ProtocolError(.capacityExceeded)
        }
        guard let slot = ioRegistry.firstFreeSlot() else {
            throw ProtocolError(.capacityExceeded)
        }
        guard !ioRegistry.contains(id: definition.id),
              let generation = ioRegistry.generation(at: slot) else {
            throw ProtocolError(.invalidEndpoint)
        }
        let objectBytes = try copyEndpointBytes(from: definition)
        let endpointID = definition.id
        let representation = definition.representation
        let context = handler.context
        let entry = handler.entry
        try submitIoEndpointAdvertise(objectBytes: objectBytes)
        ioRegistry.commitActor(
            at: slot,
            id: endpointID,
            generation: generation,
            representation: representation,
            objectBytes: objectBytes,
            entry: entry,
            context: context
        )
        return (slot, generation, endpointID, representation)
    }

    private mutating func submitIoEndpointAdvertise(
        objectBytes: borrowing BoundedIoBytes<ioValueCapacity>
    ) throws(ProtocolError) {
        var storage = (
            InlineArray<ioValueCapacity, UInt8>(repeating: 0),
            InlineArray<ioValueCapacity, UInt8>(repeating: 0)
        )
        var length = 0
        var encodeError: ProtocolError?
        objectBytes.withBytes { objectSlice in
            // `{"object":` + objectBytes + `}` adds 11 bytes.
            guard objectSlice.length <= frameCapacity - 11 else {
                encodeError = ProtocolError(.capacityExceeded)
                return
            }
            withUnsafeMutableBytes(of: &storage) { rawBuffer in
                guard rawBuffer.count >= objectSlice.length + 11,
                      let base = rawBuffer.baseAddress?.assumingMemoryBound(to: UInt8.self) else {
                    encodeError = ProtocolError(.capacityExceeded)
                    return
                }
                var writer = WireWriter(buffer: base, capacity: rawBuffer.count)
                do throws(WireEncodeError) {
                    try writer.beginObject()
                    try writer.writeKey("object")
                    try writer.writeRawValue(objectSlice)
                    try writer.endObject()
                    length = writer.position
                } catch {
                    encodeError = ProtocolError(.capacityExceeded)
                }
            }
        }
        if let encodeError { throw encodeError }
        guard length > 0, length <= frameCapacity else {
            throw ProtocolError(.capacityExceeded)
        }
        var outcome: ProtocolProcessOutcome = .rejected(.capacityExceeded)
        withUnsafeBytes(of: storage) { rawBuffer in
            let payload = ByteSlice(
                bytes: rawBuffer.baseAddress!.assumingMemoryBound(to: UInt8.self),
                length: length
            )
            outcome = send(.advertise(sourceID: registryID.uuid, payload: payload), nowMS: 0)
        }
        guard case .accepted = outcome else {
            switch outcome {
            case .rejected(let code): throw ProtocolError(code)
            case .ignored: throw ProtocolError(.malformedPayload)
            case .accepted: return
            }
        }
    }

    mutating func replayIoAdvertisement<Value: IoEndpointValue>(
        for source: IoSource<Value>
    ) throws(ProtocolError) {
        guard sink.count == 0, receiveContext == nil else { throw ProtocolError(.capacityExceeded) }
        guard let slot = ioRegistry.sourceSlot(for: source, registryID: registryID),
              let record = ioRegistry.endpoint(at: slot) else { throw ProtocolError(.invalidEndpoint) }
        try submitIoEndpointAdvertise(objectBytes: record.objectBytes)
    }

    mutating func replayIoAdvertisement<Value: IoEndpointValue>(
        for actor: IoActor<Value>
    ) throws(ProtocolError) {
        guard sink.count == 0, receiveContext == nil else { throw ProtocolError(.capacityExceeded) }
        guard let slot = ioRegistry.actorSlot(for: actor, registryID: registryID),
              let record = ioRegistry.endpoint(at: slot) else { throw ProtocolError(.invalidEndpoint) }
        try submitIoEndpointAdvertise(objectBytes: record.objectBytes)
    }
}
// swiftlint:enable type_body_length

func dispatchStaticIoDelivery<let capacity: Int, let ioValueCapacity: Int>(
    _ delivery: borrowing BorrowedProtocolDelivery,
    registry: borrowing StaticIoEndpointRegistry<capacity, ioValueCapacity>,
    receiveContext: StaticIoReceiveContext?
) {
    guard delivery.payload.length <= ioValueCapacity,
          case .ioActor(let actorUUID) = delivery.deliveryKey,
          let routeKind: IoRouteKind = {
              switch delivery.routeClassification {
              case .coaty: return .coaty
              case .external: return .external
              case .unrelated: return nil
              }
          }(),
          let context = receiveContext,
          let slot = registry.actorSlot(forID: ObjectID(uuid: actorUUID)),
          let actorRecord = registry.endpoint(at: slot),
          let actor = registry.actor(at: slot),
          actorRecord.role == .actor,
          actorRecord.id.uuid == actorUUID,
          let entry = actor.entry else { return }
    entry.invoke(
        context: actor.context,
        payload: delivery.payload,
        representation: actorRecord.representation,
        sourceID: delivery.routingKey.sourceID,
        actorID: actorUUID,
        receivedAtMS: context.receivedAtMS,
        associationGeneration: context.associationGeneration,
        routeKind: routeKind
    )
}

private func copyEndpointBytes<let ioValueCapacity: Int>(
    from definition: borrowing BoundedIoSourceEndpointDefinition<ioValueCapacity>
) throws(ProtocolError) -> BoundedIoBytes<ioValueCapacity> {
    var result: BoundedIoBytes<ioValueCapacity>?
    var copyError: ProtocolError?
    definition.withObjectBytes { bytes in
        do throws(ProtocolError) {
            result = try BoundedIoBytes<ioValueCapacity>(copying: bytes)
        } catch {
            copyError = error
        }
    }
    if let copyError { throw copyError }
    guard let result else { throw ProtocolError(.capacityExceeded) }
    return result
}

private func copyEndpointBytes<let ioValueCapacity: Int>(
    from definition: borrowing BoundedIoActorEndpointDefinition<ioValueCapacity>
) throws(ProtocolError) -> BoundedIoBytes<ioValueCapacity> {
    var result: BoundedIoBytes<ioValueCapacity>?
    var copyError: ProtocolError?
    definition.withObjectBytes { bytes in
        do throws(ProtocolError) {
            result = try BoundedIoBytes<ioValueCapacity>(copying: bytes)
        } catch {
            copyError = error
        }
    }
    if let copyError { throw copyError }
    guard let result else { throw ProtocolError(.capacityExceeded) }
    return result
}

private func encodeIoValue<Value: IoEndpointValue, let ioValueCapacity: Int>(
    _ value: borrowing Value,
    representation: IoValueRepresentation
) throws(ProtocolError) -> BoundedIoBytes<ioValueCapacity> {
    var result: BoundedIoBytes<ioValueCapacity>?
    var copyError: ProtocolError?
    do {
        try value.withEncodedIoPayload(representation: representation) { bytes in
            do throws(ProtocolError) {
                result = try BoundedIoBytes<ioValueCapacity>(copying: bytes)
            } catch {
                copyError = error
            }
        }
    } catch let error as IoValueError {
        switch error {
        case .capacityExceeded:
            throw ProtocolError(.capacityExceeded)
        case .invalidValue:
            throw ProtocolError(.malformedPayload)
        }
    } catch {
        throw ProtocolError(.malformedPayload)
    }
    if let copyError { throw copyError }
    guard let result else { throw ProtocolError(.malformedPayload) }
    return result
}
