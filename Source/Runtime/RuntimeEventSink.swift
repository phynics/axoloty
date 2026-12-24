// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Synchronization

/// Keep the legacy AsyncStream contract. A hosted stream must also know
/// when a queued value is delivered, abandoned, evicted or discarded at stop.
enum RuntimeEventSink<Element: Sendable>: Sendable {
    case legacy(AsyncStream<Element>.Continuation)
    case hosted(RuntimeHostedEvents<Element>)

    @discardableResult
    func yield(_ value: Element, lease: RuntimeFrameLease? = nil) -> Bool {
        switch self {
        case .legacy(let continuation):
            if case .dropped = continuation.yield(value) { return false }
            return true
        case .hosted(let events):
            return events.yield(RuntimeHeld(value: value, lease: lease))
        }
    }

    /// Bytes that queued values of a hosted stream hold.
    var heldBytes: Int {
        switch self {
        case .legacy: 0
        case .hosted(let events): events.heldBytes
        }
    }

    /// Whether a hosted stream still takes values.
    var isAccepting: Bool {
        switch self {
        case .legacy: true
        case .hosted(let events): events.isAccepting
        }
    }

    /// Discards the oldest queued value of a hosted stream.
    func evictOldest() {
        if case .hosted(let events) = self { events.evictOldest() }
    }

    /// Yields into a scoped buffer.
    ///
    /// - Returns: How many values were lost: this one, or evicted ones.
    func yield(
        _ value: Element, lease: RuntimeFrameLease?, charging budget: RuntimeFrameBudget?, bytes: Int
    ) -> Int {
        switch self {
        case .legacy:
            return yield(value, lease: lease) ? 0 : 1
        case .hosted(let events):
            return events.yield(RuntimeHeld(value: value, lease: lease), charging: budget, bytes: bytes)
        }
    }

    /// Finishes and discards anything a hosted stream still holds.
    func finish() {
        switch self {
        case .legacy(let continuation): continuation.finish()
        case .hosted(let events): events.finish()
        }
    }

    /// Stops admission and leaves queued values readable.
    func close() {
        switch self {
        case .legacy(let continuation): continuation.finish()
        case .hosted(let events): events.close()
        }
    }
}

/// AsyncStream buffers only wakeups. Dequeuing transfers the value without
/// its lease, so an application can keep the value after the budget recovers.
final class RuntimeHostedEvents<Element: Sendable>: Sendable {
    private struct State: Sendable {
        var queue: [RuntimeHeld<Element>] = []
        var readers = 0
        var finished = false
    }

    private final class Reader: Sendable {
        let events: RuntimeHostedEvents
        init(_ events: RuntimeHostedEvents) { self.events = events }
        deinit { events.abandonReader() }
    }

    private let state = Mutex(State())
    private let capacity: Int
    private let keepNewest: Bool
    private let wakeups: AsyncStream<Void>
    private let continuation: AsyncStream<Void>.Continuation

    init(capacity: Int, keepNewest: Bool) {
        self.capacity = capacity
        self.keepNewest = keepNewest
        (wakeups, continuation) = AsyncStream.makeStream(bufferingPolicy: .bufferingOldest(capacity))
    }

    func stream() -> AsyncStream<Element> {
        state.withLock { $0.readers += 1 }
        let reader = Reader(self)
        return AsyncStream(unfolding: {
            await reader.events.next()
        }, onCancel: { reader.events.finish() })
    }

    private func next() async -> Element? {
        var iterator = wakeups.makeAsyncIterator()
        while await iterator.next() != nil {
            if let item = state.withLock({ $0.queue.isEmpty ? nil : $0.queue.removeFirst() }) {
                return item.value
            }
        }
        return nil
    }

    private func abandonReader() {
        state.withLock {
            $0.readers -= 1
            if $0.readers == 0 { $0.queue.removeAll() }
        }
    }

    var heldBytes: Int {
        state.withLock { $0.queue.reduce(0) { $0 + ($1.lease?.count ?? 0) } }
    }

    var isAccepting: Bool { state.withLock { !$0.finished && $0.readers > 0 } }

    /// The wakeup of the discarded value stays and finds the next one, or
    /// nothing, in which case the reader waits again.
    func evictOldest() {
        state.withLock { if !$0.queue.isEmpty { $0.queue.removeFirst() } }
    }

    func yield(_ item: RuntimeHeld<Element>) -> Bool {
        state.withLock { state in
            guard !state.finished, state.readers > 0 else { return true }
            let full = state.queue.count == capacity
            if full {
                guard keepNewest else { return false }
                state.queue.removeFirst()
            }
            state.queue.append(item)
            if !full { continuation.yield(()) }
            return !full
        }
    }

    /// Yields a value that also needs a reservation from `budget`, shared by
    /// all scopes. A buffer that keeps the newest evicts its oldest values only
    /// when that makes room; otherwise the new value is dropped and the queue
    /// stays. Only the executor reserves from the scope budget, and releases
    /// elsewhere only add room, so checking before reserving is safe.
    ///
    /// - Returns: How many values were lost.
    func yield(_ item: RuntimeHeld<Element>, charging budget: RuntimeFrameBudget?, bytes: Int) -> Int {
        state.withLock { state in
            guard !state.finished, state.readers > 0 else { return 0 }
            let full = state.queue.count == capacity
            if full, !keepNewest { return 1 }
            var evictions = full ? 1 : 0
            var item = item
            if let budget {
                var freed = state.queue.prefix(evictions).reduce((frames: 0, bytes: 0)) { freed, held in
                    (freed.frames + 1, freed.bytes + (held.scopeLease?.count ?? 0))
                }
                while keepNewest, evictions < state.queue.count,
                      !budget.admits(bytes, afterReleasing: freed.frames, bytes: freed.bytes) {
                    freed = (freed.frames + 1, freed.bytes + (state.queue[evictions].scopeLease?.count ?? 0))
                    evictions += 1
                }
                if !budget.admits(bytes, afterReleasing: freed.frames, bytes: freed.bytes) {
                    // Fails too, and counts the one rejection.
                    _ = try? budget.reserve(bytes)
                    return 1
                }
                state.queue.removeFirst(evictions)
                do throws(RuntimeRetentionRejection) {
                    item.scopeLease = try budget.reserve(bytes)
                } catch {
                    return evictions + 1
                }
            } else {
                state.queue.removeFirst(evictions)
            }
            state.queue.append(item)
            continuation.yield(())
            return evictions
        }
    }

    func finish() {
        state.withLock {
            $0.finished = true
            $0.queue.removeAll()
        }
        continuation.finish()
    }

    /// Buffered wakeups still drain the queue after the stream finishes.
    func close() {
        state.withLock { $0.finished = true }
        continuation.finish()
    }
}
