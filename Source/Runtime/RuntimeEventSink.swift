// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Synchronization

/// Keep the legacy AsyncStream contract. The hosted trial must also know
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

    func finish() {
        switch self {
        case .legacy(let continuation): continuation.finish()
        case .hosted(let events): events.finish()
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

    func finish() {
        state.withLock {
            $0.finished = true
            $0.queue.removeAll()
        }
        continuation.finish()
    }
}
