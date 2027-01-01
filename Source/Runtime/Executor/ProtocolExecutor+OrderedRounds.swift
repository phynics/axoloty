// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire

extension ProtocolExecutor {
    func startOrderedRound(
        _ token: OrderedReaderToken, payload: [UInt8], timeoutMS: UInt32
    ) throws(RuntimeOrderedReader.Failure) -> UInt64 {
        guard timeoutMS > 0, timeoutMS <= Int32.max else { throw .invalidConfiguration }
        let now = presenceClock.nowMS()
        expireOrderedRounds(at: now)
        guard state == .running, !Task.isCancelled,
              let reader = orderedReaders.first(where: { $0.token === token }) else { throw .unavailable }
        guard reader.round == nil else { throw .busy }
        let (deadline, overflow) = now.addingReportingOverflow(UInt64(timeoutMS))
        guard !overflow else { throw .invalidConfiguration }
        guard orderedLimit(reader, changes: 1, bytes: payload.count) == nil else { throw .capacityExceeded }

        // No suspension from this check through admission and the start marker.
        // The reader owns the deadline. The ledger otherwise compares a
        // frame's UInt32 receipt time with a different clock at admission.
        let id = makeCorrelationID()
        let receipt = publish(
            RuntimeOperation(
                capability: .discover, sourceID: definition.sourceID, correlationID: id,
                payload: payload
            ), nowMS: monotonicNowMS()
        )
        guard receipt == .accepted else { throw .rejected(receipt) }
        guard state == .running else {
            // A strict local stream can fail during publication.
            retireOrderedRequest(id, end: .cancelled)
            throw .unavailable
        }
        processor.markScoped(correlationID: id)
        let start = reader.ordinal + 1
        reader.round = .init(start: start, id: id, deadline: deadline, bytes: payload.count)
        offerOrdered(.started(deadlineMS: deadline), to: reader, at: now)
        scheduleOrderedDeadline()
        return start
    }

    func finishOrderedRound(_ token: OrderedReaderToken, ordinal: UInt64) {
        guard let reader = orderedReaders.first(where: { $0.token === token }),
              let round = reader.round, round.start == ordinal else { return }
        let now = presenceClock.nowMS()
        endOrderedRound(reader, reason: now >= round.deadline ? .deadline : .completed, at: now)
    }

    func cancelOrderedRequest(_ id: UUID16) {
        guard let reader = orderedReaders.first(where: { $0.round?.id == id }) else { return }
        endOrderedRound(reader, reason: .cancelled, at: presenceClock.nowMS())
    }

    func expireOrderedRounds(at now: UInt64) {
        for reader in orderedReaders {
            if let round = reader.round, now >= round.deadline {
                endOrderedRound(reader, reason: .deadline, at: now)
            }
        }
    }

    private func endOrderedRound(
        _ reader: OrderedSubscription, reason: RuntimeOrderedReader.RoundEnd, at now: UInt64
    ) {
        offerOrdered(.ended(reason), to: reader, at: now)
        retireOrderedRound(reader, end: reason == .deadline ? .deadlineExpired : .completed)
    }

    func retireOrderedRound(_ reader: OrderedSubscription, end: RuntimeScopeEnd) {
        guard let round = reader.round else { return }
        reader.round = nil
        reader.fences.removeAll()
        reader.keys = reader.keys.filter { $0.value != .withdrawn }
        retireOrderedRequest(round.id, end: end)
        scheduleOrderedDeadline()
    }

    private func retireOrderedRequest(_ id: UUID16, end: RuntimeScopeEnd) {
        retireScopedRequest(id, end: end, detail: "ordered discovery retired")
        links.openDiscovers.removeValue(forKey: id)
        links.unsentRepetitions.removeAll {
            if case let .discover(candidate) = $0 { return candidate == id }
            return false
        }
    }

    /// Presence sweeps service rounds on enabled hosts. Timed reads need a
    /// precise wake even between sweeps or during a transport interruption.
    func scheduleOrderedDeadline() {
        let read = orderedReaders.compactMap { $0.readDeadline }.min()
        let round = presencePolicy == .disabled ? orderedReaders.compactMap { $0.round?.deadline }.min() : nil
        let next = [read, round].compactMap { $0 }.min()
        guard next != orderedDeadline else { return }
        orderedDeadlineTask?.cancel()
        orderedDeadline = next
        orderedDeadlineTask = nil
        guard let next else { return }
        orderedDeadlineTask = Task { [weak self, clock = presenceClock] in
            await clock.sleepUntilMS(next)
            guard !Task.isCancelled else { return }
            await self?.wakeOrderedReaders(at: clock.nowMS())
        }
    }

    private func wakeOrderedReaders(at now: UInt64) {
        for reader in orderedReaders { expireOrderedRead(reader, at: now) }
        expireOrderedRounds(at: now)
    }

    /// Transport epoch and recovery generation serve different purposes.
    /// Several failed attempts during one interruption yield only one reset.
    func transitionOrderedReaders(to next: RuntimeLifecycleState) {
        let now = presenceClock.nowMS()
        for reader in orderedReaders {
            switch next {
            case .reconnecting:
                reader.generation += 1
                reader.discardUnread()
                // Preserve only the identity of formerly managed leases, so
                // a genuine renewal can attest liveness without replaying data.
                reader.keys = reader.keys.compactMapValues { membership in
                    membership == .known(.leased) || membership == .suspendedLease ? .suspendedLease : nil
                }
                offerOrdered(.interrupted, to: reader, at: now)
                retireOrderedRound(reader, end: .disconnected)
            case .running:
                offerOrdered(.resumed, to: reader, at: now)
            case .failed:
                detachOrderedReader(reader.token, ending: .failed)
            case .stopping, .stopped, .closed:
                detachOrderedReader(reader.token, ending: .stopped)
            case .starting:
                break
            }
        }
    }
}
