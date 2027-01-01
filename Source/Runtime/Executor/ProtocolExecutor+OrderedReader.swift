// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire
import Synchronization

/// Only a terminal marker survives removal from the executor. An escaped
/// handle can drain it once but cannot keep a queue or registration alive.
final class OrderedReaderToken: Sendable {
    let id: UUID16
    let terminal = Mutex<RuntimeOrderedReader.Batch?>(nil)

    init(id: UUID16) { self.id = id }
}

/// All mutable registration state belongs to one ProtocolExecutor.
final class OrderedSubscription {
    typealias Reader = RuntimeOrderedReader
    typealias Read = Result<Reader.ReadResult, Reader.Failure>

    struct Round {
        let start: UInt64
        let id: UUID16
        let deadline: UInt64
        let bytes: Int
    }

    struct Entry {
        let batch: Reader.Batch
        let cost: Int
    }

    enum Membership: Equatable {
        case known(Reader.Tracking?)
        case suspendedLease
        case withdrawn
    }

    let token: OrderedReaderToken
    let types: [String]
    let source: UUID16?
    let object: UUID16?
    let channel: String?
    let limits: Reader.Limits

    var generation: UInt64 = 0
    var ordinal: UInt64 = 0
    var keys: [Reader.Key: Membership] = [:]
    var fences: Set<Reader.Key> = []
    var round: Round?
    var waiting: CheckedContinuation<Read, Never>?
    var readDeadline: UInt64?
    var queue: [Entry] = []
    var unreadChanges = 0
    var unreadBytes = 0
    var bytes: Int { unreadBytes + (round?.bytes ?? 0) }

    init(
        token: OrderedReaderToken, types: [String], source: UUID16?, object: UUID16?,
        channel: String?, limits: Reader.Limits
    ) {
        self.token = token
        self.types = types
        self.source = source
        self.object = object
        self.channel = channel
        self.limits = limits
    }

    func batch(
        _ change: Reader.Change, at now: UInt64, event: RuntimeEventValue? = nil
    ) -> Reader.Batch {
        ordinal += 1
        return Reader.Batch(
            lifetime: token.id, ordinal: ordinal, generation: generation,
            round: round?.start, commitMS: now, change: change, event: event
        )
    }

    func discardUnread() {
        queue.removeAll()
        unreadChanges = 0
        unreadBytes = 0
    }

    func dequeue() -> Reader.Batch {
        let entry = queue.removeFirst()
        unreadChanges -= entry.cost
        unreadBytes -= entry.batch.event?.value.count ?? 0
        return entry.batch
    }
}

extension ProtocolExecutor {
    func attachOrderedReader(
        types: [String], source: UUID16?, object: UUID16?, channel: String?, limits: RuntimeOrderedReader.Limits
    ) throws(RuntimeOrderedReader.Failure) -> OrderedReaderToken {
        guard state == .running, !Task.isCancelled else { throw .unavailable }
        guard (1...16).contains(types.count),
              types.allSatisfy({ (1...128).contains($0.utf8.count) }),
              channel.map({ (1...256).contains($0.utf8.count) }) ?? true,
              (1...512).contains(limits.keys), (1...512).contains(limits.batches),
              (1...1_024).contains(limits.changes), (1...8_388_608).contains(limits.bytes) else {
            throw .invalidConfiguration
        }
        let observations = scopes.count { $0.correlationID == nil }
        guard orderedReaders.count < 8,
              eventRegistrations.count + observations + orderedReaders.count < definition.capacities.eventStreams else {
            throw .capacityExceeded
        }
        let token = OrderedReaderToken(id: makeCorrelationID())
        orderedReaders.append(OrderedSubscription(
            token: token, types: types, source: source, object: object, channel: channel, limits: limits
        ))
        return token
    }

    func isCurrentOrderedBatch(_ batch: RuntimeOrderedReader.Batch, token: OrderedReaderToken) -> Bool {
        state == .running && token.id == batch.lifetime
            && orderedReaders.contains { $0.token === token && $0.generation == batch.generation }
    }

    func orderedReaderSnapshot() -> RuntimeOrderedReader.Snapshot {
        let requests = orderedReaders.compactMap { $0.round?.id }
        return .init(
            registrations: orderedReaders.count,
            keys: orderedReaders.reduce(0) { $0 + $1.keys.count },
            batches: orderedReaders.reduce(0) { $0 + $1.queue.count },
            changes: orderedReaders.reduce(0) { $0 + $1.unreadChanges },
            bytes: orderedReaders.reduce(0) { $0 + $1.bytes },
            rounds: requests.count, timedReads: orderedReaders.count { $0.readDeadline != nil },
            hasDeadlineTask: orderedDeadlineTask != nil,
            repeatEntries: requests.reduce(0) { $0 + (links.openDiscovers[$1]?.answerCount ?? 0) }
        )
    }

    func nextOrderedBatch(_ token: OrderedReaderToken, untilMS: UInt64?) async -> OrderedSubscription.Read {
        if Task.isCancelled { detachOrderedReader(token) }
        guard let reader = orderedReaders.first(where: { $0.token === token }) else {
            return .success(token.terminal.withLock { marker in
                defer { marker = nil }
                return marker.map(RuntimeOrderedReader.ReadResult.batch) ?? .end
            })
        }
        guard reader.waiting == nil else { return .failure(.busy) }
        if let first = reader.queue.first {
            if let untilMS, first.batch.commitMS >= untilMS { return .success(.deadline) }
            return .success(.batch(reader.dequeue()))
        }
        if let untilMS, presenceClock.nowMS() >= untilMS { return .success(.deadline) }
        return await withCheckedContinuation {
            reader.waiting = $0
            reader.readDeadline = untilMS
            if untilMS != nil { scheduleOrderedDeadline() }
        }
    }

    func expireOrderedRead(_ reader: OrderedSubscription, at now: UInt64) {
        guard let deadline = reader.readDeadline, now >= deadline else { return }
        resumeOrderedRead(reader, with: .deadline)
    }

    private func resumeOrderedRead(_ reader: OrderedSubscription, with result: RuntimeOrderedReader.ReadResult) {
        let waiting = reader.waiting
        reader.waiting = nil
        if reader.readDeadline != nil {
            reader.readDeadline = nil
            scheduleOrderedDeadline()
        }
        waiting?.resume(returning: .success(result))
    }

    /// Detach before resuming a waiter. The first terminal transition wins.
    func detachOrderedReader(_ token: OrderedReaderToken, ending: RuntimeOrderedReader.Change? = nil) {
        guard let index = orderedReaders.firstIndex(where: { $0.token === token }) else { return }
        let reader = orderedReaders.remove(at: index)
        let marker = ending.map { reader.batch($0, at: presenceClock.nowMS()) }
        retireOrderedRound(reader, end: .cancelled)
        reader.discardUnread()
        reader.keys.removeAll()
        if reader.waiting != nil {
            resumeOrderedRead(reader, with: marker.map(RuntimeOrderedReader.ReadResult.batch) ?? .end)
        } else {
            token.terminal.withLock { $0 = marker }
        }
    }

    /// Check local limits first. Each earlier reader keeps its unread batches
    /// if a later reader cannot fit. A multi-key withdrawal occupies one batch.
    ///
    /// These limits alone bound what unread batches retain. They take no
    /// reservation of the ingress or the scopes, so a reader that does not drain
    /// cannot take room from received frames or from other scopes.
    func orderedLimit(
        _ reader: OrderedSubscription, changes: Int, bytes: Int, addingKey: Bool = false
    ) -> RuntimeOrderedReader.Limit? {
        if addingKey && reader.keys.count >= reader.limits.keys { return .keys }
        if reader.queue.count >= reader.limits.batches { return .batches }
        if changes > reader.limits.changes - reader.unreadChanges { return .changes }
        if bytes > reader.limits.bytes - reader.bytes { return .bytes }
        if addingKey && orderedReaders.reduce(0, { $0 + $1.keys.count }) >= 1_024 { return .shared }
        if changes + orderedReaders.reduce(0, { $0 + $1.unreadChanges }) > 2_048 { return .shared }
        if bytes + orderedReaders.reduce(0, { $0 + $1.bytes }) > 16_777_216 { return .shared }
        return nil
    }

    @discardableResult
    func offerOrdered(
        _ change: RuntimeOrderedReader.Change, to reader: OrderedSubscription, at now: UInt64,
        event: RuntimeEventValue? = nil, addingKey: Bool = false
    ) -> Bool {
        let cost: Int
        if case let .removed(keys, _) = change { cost = keys.count } else { cost = 1 }
        let bytes = event?.value.count ?? 0
        if let limit = orderedLimit(reader, changes: cost, bytes: bytes, addingKey: addingKey) {
            detachOrderedReader(reader.token, ending: .gap(limit))
            return false
        }
        let batch = reader.batch(change, at: now, event: event)
        // The actor can accept a delivery before a due sleeper runs.
        expireOrderedRead(reader, at: now)
        if reader.waiting != nil {
            resumeOrderedRead(reader, with: .batch(batch))
        } else {
            reader.queue.append(.init(batch: batch, cost: cost))
            reader.unreadBytes += bytes
            reader.unreadChanges += cost
        }
        return true
    }
}
