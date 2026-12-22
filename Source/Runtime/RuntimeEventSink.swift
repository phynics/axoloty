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

    /// Yields into a scoped buffer.
    ///
    /// - Returns: `false` when a value was lost: this one, or an evicted one.
    func yield(
        _ value: Element, lease: RuntimeFrameLease?, charging budget: RuntimeFrameBudget?, bytes: Int
    ) -> Bool {
        switch self {
        case .legacy:
            return yield(value, lease: lease)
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

    /// Yields a value that also needs a reservation from `budget`. A buffer
    /// that keeps the newest evicts the oldest to make room; otherwise a value
    /// that does not fit is dropped and queued values stay.
    func yield(_ item: RuntimeHeld<Element>, charging budget: RuntimeFrameBudget?, bytes: Int) -> Bool {
        state.withLock { state in
            guard !state.finished, state.readers > 0 else { return true }
            var item = item
            var lost = false
            if state.queue.count == capacity {
                guard keepNewest else { return false }
                state.queue.removeFirst()
                lost = true
            }
            while let budget {
                do throws(RuntimeRetentionRejection) {
                    item.scopeLease = try budget.reserve(bytes)
                    break
                } catch {
                    guard keepNewest, !state.queue.isEmpty else { return false }
                    state.queue.removeFirst()
                    lost = true
                }
            }
            state.queue.append(item)
            continuation.yield(())
            return !lost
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
