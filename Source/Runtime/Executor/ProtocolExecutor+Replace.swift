// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@_spi(AxolotyProtocol) import AxolotyWire

/// New bytes for one local object, encoded and ready to send.
struct RuntimeReplacement {
    let objectID: UUID16
    /// The complete Advertise.
    let envelope: [UInt8]
    /// The complete Deadvertise of the object that the new one replaces.
    let withdrawal: [UInt8]
    let leaseMS: UInt32?
}

/// What came of one try to replace an object.
enum RuntimeReplacementOutcome {
    case finished(RuntimeReceipt)
    /// Nothing changed. Queued messages take the places that it needs.
    case waitsForSends
    /// Nothing changed. Retained payloads take the bytes that it needs.
    case waitsForBudget
}

// A replacement withdraws an object and advertises its new bytes in one actor
// turn. Everything that can refuse the Advertise is checked before the
// withdrawal, so the object is never withdrawn without its successor.
extension ProtocolExecutor {
    /// Replaces an object, or waits until both messages have room.
    func replace(
        objectID: UUID16, object: [UInt8], leaseMS: UInt32?, waitingUntil deadline: ContinuousClock.Instant
    ) async -> RuntimeReceipt {
        guard state == .running else { return .rejected(.notRunning(state)) }
        if let leaseMS {
            guard presencePolicy == .enabled else { return .rejected(.protocol(.unsupportedCapability)) }
            guard (1_000...3_600_000).contains(leaseMS) else { return .rejected(.malformedPayload) }
        }
        if let rejection = applicationObjectRejection(objectID: objectID, object: object) {
            return .rejected(rejection)
        }
        let replacement: RuntimeReplacement
        do {
            replacement = RuntimeReplacement(
                objectID: objectID,
                envelope: try applicationEnvelope(object: object, leaseMS: leaseMS),
                withdrawal: try RuntimeWirePayload.deadvertise(uuid: objectID, profile: wireProfile),
                leaseMS: leaseMS
            )
        } catch {
            return .rejected(error.code == .capacityExceeded ? .capacityExceeded : .malformedPayload)
        }
        return await perform(.replacement(replacement), waitingUntil: deadline)
    }

    /// Queues the withdrawal and the Advertise, or changes nothing.
    func replace(_ replacement: RuntimeReplacement) -> RuntimeReplacementOutcome {
        guard state == .running else { return .finished(.rejected(.notRunning(state))) }
        let sourceID = definition.sourceID
        if replacement.leaseMS != nil,
           localPresence.contains(where: {
               $0.sourceID == sourceID && $0.objectID == replacement.objectID && $0.envelope == replacement.envelope
           }) {
            return .finished(.accepted)
        }
        let publications: Int
        do throws(ProtocolError) {
            publications = try publicationCount(ofAdvertise: replacement.envelope)
        } catch {
            return .finished(receipt(for: .rejected(error.code)))
        }
        let isHeld = processor.hasLocalObject(sourceID: sourceID, objectID: replacement.objectID)
        let places = publications + (isHeld ? 1 : 0)
        guard places <= definition.capacities.dispatch else { return .finished(.rejected(.capacityExceeded)) }
        // An operation that was accepted earlier goes first. It can name this object.
        guard offlineOperations.isEmpty, remainingOutboundCapacity >= places else { return .waitsForSends }
        guard outboundBudget?.admits([replacement.envelope.count] + (isHeld ? [replacement.withdrawal.count] : []))
            != false else { return .waitsForBudget }

        let advertise = RuntimeOperation.advertise(sourceID: sourceID, payload: replacement.envelope)
        // Reserved before the withdrawal, which must not go out alone.
        let lease: RuntimeFrameLease?
        do throws(RuntimeRetentionRejection) {
            lease = replacement.leaseMS == nil
                ? try outboundBudget?.reserve(replacement.envelope.count)
                : try reservePresence(replacement.envelope, replacing: replacement.objectID)
        } catch {
            recordOutboundPressure(error)
            return .finished(.rejected(.capacityExceeded))
        }
        if isHeld {
            let receipt = publish(
                .deadvertise(sourceID: sourceID, payload: replacement.withdrawal), nowMS: monotonicNowMS()
            )
            guard receipt == .accepted else {
                // The releases of its IO associations can wait for room too.
                return receipt == .rejected(.capacityExceeded) && pendingReleases > 0
                    ? .waitsForSends : .finished(receipt)
            }
        }
        // A full event stream can fail the runtime at the withdrawal. The
        // runtime is then terminal, and the new bytes are not sent.
        guard state == .running else { return .finished(.rejected(.notRunning(state))) }
        guard let leaseMS = replacement.leaseMS else {
            return .finished(publish(advertise, nowMS: monotonicNowMS(), reservation: lease))
        }
        return .finished(declarePresence(
            objectID: replacement.objectID, envelope: replacement.envelope, leaseMS: leaseMS, lease: lease
        ))
    }

    private func publicationCount(ofAdvertise envelope: [UInt8]) throws(ProtocolError) -> Int {
        let sourceID = definition.sourceID
        let result: Result<Int, ProtocolError> = envelope.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return .failure(ProtocolError(.malformedPayload)) }
            do throws(ProtocolError) {
                return .success(try processor.checkLocalAdvertise(ProtocolLocalOperation(
                    capability: .advertise, sourceID: sourceID, payload: ByteSlice(bytes: base, length: buffer.count)
                )))
            } catch {
                return .failure(error)
            }
        }
        return try result.get()
    }
}
