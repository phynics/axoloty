// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
import AxolotyTestSupport
import Synchronization
import Testing

/// Sleeps that last until the test ends them.
///
/// A cancelled sleep returns normally, so the runtime also sees late timers.
private final class ManualSleep: Sendable {
    private let state = Mutex<(waits: [Duration], wake: AsyncStream<Void>.Continuation?)>(([], nil))

    var waits: [Duration] { state.withLock { $0.waits } }

    /// No jitter, so tests can compare the waits.
    var timing: RuntimeReconnectTiming {
        RuntimeReconnectTiming(jitter: { $0 }, sleep: { await self.sleep($0) })
    }

    private func sleep(_ duration: Duration) async {
        let (stream, wake) = AsyncStream<Void>.makeStream()
        state.withLock {
            $0.waits.append(duration)
            $0.wake = wake
        }
        for await _ in stream { return }
    }

    /// Ends the wait number `count`, once it was requested.
    func end(_ count: Int) async throws {
        try await waitUntil("wait \(count)") { self.waits.count >= count }
        state.withLock { $0.wake }?.yield()
    }
}

/// A transport whose connection the test can lose, refuse and hold.
private actor LossyTransport: AxolotyRuntimeTransport {
    nonisolated let capabilities: RuntimeTransportCapabilities
    private(set) var starts = 0
    private(set) var isConnected = false
    private var refusals = 0
    private var holdsNextStart = false
    private var heldStart: CheckedContinuation<Bool, Never>?
    private var failsNextSend = false
    private var failure: (@Sendable (RuntimeTransportFailure) -> Void)?
    private var recovery: (@Sendable () -> Void)?

    init(_ capabilities: RuntimeTransportCapabilities = []) { self.capabilities = capabilities }

    var isHoldingStart: Bool { heldStart != nil }

    func refuseStarts(_ count: Int) { refusals = count }
    func holdNextStart() { holdsNextStart = true }
    func releaseStart() {
        finishHeldStart(connected: true)
    }
    private func finishHeldStart(connected: Bool) {
        heldStart?.resume(returning: connected)
        heldStart = nil
    }
    func failNextSend() { failsNextSend = true }
    func recover() { recovery?() }
    func lose() {
        isConnected = false
        failure?(RuntimeTransportFailure(code: .brokerUnavailable, detail: "connection lost"))
    }

    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
        lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {
        _ = (receive, lastWill)
        starts += 1
        if holdsNextStart {
            holdsNextStart = false
            guard await withCheckedContinuation({ heldStart = $0 }) else {
                throw AxolotyError.runtime(code: .cancelled, reason: "stopped")
            }
        }
        guard refusals == 0 else {
            refusals -= 1
            throw AxolotyError.runtime(code: .brokerUnavailable, reason: "refused")
        }
        isConnected = true
    }

    func stop() async {
        isConnected = false
        finishHeldStart(connected: false)
    }
    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async { failure = handler }
    func setRecoveryHandler(_ handler: @escaping @Sendable () -> Void) async { recovery = handler }
    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        _ = effect
        guard failsNextSend else { return }
        failsNextSend = false
        throw AxolotyError.runtime(code: .brokerUnavailable, reason: "send failed")
    }
}

private struct BodyFailure: Error {}

/// Runs `body` in `withRunning` with waits that only the test ends.
private func withReconnect<Value: Sendable>(
    _ transport: LossyTransport, _ sleep: ManualSleep, policy: RuntimeReconnectPolicy = .backoff(),
    _ body: @escaping @Sendable (AxolotyRuntime) async throws -> Value
) async throws -> Value {
    let runtime = AxolotyRuntime(definition: try makeDefinition(), transport: transport)
    return try await runtime.withRunning(
        reconnect: policy, hooks: RuntimeStartHooks(reconnectTiming: sleep.timing), body
    )
}

private func waitFor(_ state: RuntimeState, _ runtime: AxolotyRuntime) async throws {
    try await waitUntil("runtime is \(state)") { await runtime.state() == state }
}

extension AxolotyRuntimeTests {
    @Test("A lost connection is retried with growing waits that reset after success")
    func reconnectBackoff() async throws {
        let transport = LossyTransport()
        let sleep = ManualSleep()
        let policy = RuntimeReconnectPolicy.backoff(initial: .seconds(1), maximum: .seconds(3))
        try await withReconnect(transport, sleep, policy: policy) { runtime in
            await transport.refuseStarts(3)
            await transport.lose()
            for attempt in 1...4 { try await sleep.end(attempt) }
            try await waitFor(.running, runtime)
            #expect(await transport.starts == 5)
            #expect(sleep.waits == [.seconds(1), .seconds(2), .seconds(3), .seconds(3)])

            await transport.lose()
            try await sleep.end(5)
            try await waitUntil("second recovery") { await transport.starts == 6 }
            #expect(sleep.waits.last == .seconds(1))
        }
        #expect(await !transport.isConnected)
    }

    @Test("The default wait is shortened by at most one half")
    func reconnectJitter() {
        let jitter = RuntimeReconnectTiming().jitter
        for _ in 0..<100 { #expect((.milliseconds(500) ... .seconds(1)).contains(jitter(.seconds(1)))) }
        #expect(RuntimeReconnectPolicy.backoff(initial: .zero, maximum: .zero)
            == .backoff(initial: .milliseconds(1), maximum: .milliseconds(1)))
    }

    @Test("A transport that recovers by itself keeps its session")
    func reconnectAfterOwnRecovery() async throws {
        let transport = LossyTransport(.recoveryNotifications)
        let sleep = ManualSleep()
        try await withReconnect(transport, sleep) { runtime in
            await transport.lose()
            try await waitUntil("grace period") { sleep.waits == [.seconds(10)] }
            await transport.recover()
            try await waitFor(.running, runtime)
            // The recovery cancelled the wait. Its late timer keeps the session.
            #expect(await runtime.executor.automaticReconnect?.timer == nil)
            #expect(await transport.starts == 1)
        }
    }

    @Test("A transport that reports no recovery is restarted after the grace period")
    func reconnectAfterGracePeriod() async throws {
        let transport = LossyTransport(.recoveryNotifications)
        let sleep = ManualSleep()
        try await withReconnect(transport, sleep) { runtime in
            // The session is still up, so the transport never reports a recovery.
            await transport.failNextSend()
            _ = await runtime.publish(.channel(identifier: "probe", payload: Array("{}".utf8)))
            try await sleep.end(1)
            try await waitFor(.running, runtime)
            #expect(sleep.waits == [.seconds(10)])
            #expect(await transport.starts == 2)
        }
    }

    @Test("Leaving the body during an attempt closes the runtime", arguments: ["return", "throw", "cancel"])
    func reconnectExitDuringAttempt(exit: String) async throws {
        let transport = LossyTransport()
        let sleep = ManualSleep()
        let task = Task {
            try await withReconnect(transport, sleep) { _ in
                await transport.holdNextStart()
                await transport.lose()
                try await sleep.end(1)
                try await waitUntil("attempt in flight") { await transport.isHoldingStart }
                if exit == "throw" { throw BodyFailure() }
                if exit == "cancel" { try await Task.sleep(for: .seconds(60)) }
            }
        }
        if exit == "cancel" {
            try await waitUntil("attempt in flight") { await transport.isHoldingStart }
            task.cancel()
        }
        let result = await task.result
        switch exit {
        case "throw": #expect(throws: BodyFailure.self) { try result.get() }
        case "cancel": #expect(throws: CancellationError.self) { try result.get() }
        default: #expect(throws: Never.self) { try result.get() }
        }
        #expect(await transport.starts == 2)
        #expect(await !transport.isConnected)
    }

    @Test("stop() ends the retries", arguments: [false, true])
    func reconnectStopDuringRetry(duringAttempt: Bool) async throws {
        let transport = LossyTransport()
        let sleep = ManualSleep()
        try await withReconnect(transport, sleep) { runtime in
            await transport.holdNextStart()
            await transport.lose()
            try await waitUntil("first wait") { sleep.waits.count == 1 }
            if duringAttempt {
                try await sleep.end(1)
                try await waitUntil("attempt in flight") { await transport.isHoldingStart }
            }
            await runtime.stop()
            #expect(await runtime.state() == .stopped)
            #expect(await runtime.executor.automaticReconnect?.timer == nil)
        }
        #expect(await transport.starts == (duringAttempt ? 2 : 1))
        #expect(sleep.waits.count == 1)
    }

    @Test("An explicit reconnect goes before the retry")
    func reconnectExplicitDuringRetry() async throws {
        let transport = LossyTransport()
        let sleep = ManualSleep()
        try await withReconnect(transport, sleep) { runtime in
            await transport.lose()
            try await waitUntil("first wait") { sleep.waits.count == 1 }
            await transport.holdNextStart()
            let explicit = Task { await runtime.reconnect() }
            try await waitUntil("explicit attempt in flight") { await transport.isHoldingStart }
            // The retry finds the attempt running and waits again.
            try await sleep.end(1)
            try await waitUntil("second wait") { sleep.waits.count == 2 }
            await transport.releaseStart()
            await explicit.value
            #expect(await runtime.state() == .running)
            #expect(await runtime.executor.automaticReconnect?.timer == nil)
            #expect(await transport.starts == 2)
        }
    }

    @Test("The manual policy leaves the reconnect to the body")
    func reconnectManual() async throws {
        let transport = LossyTransport()
        let sleep = ManualSleep()
        try await withReconnect(transport, sleep, policy: .manual) { runtime in
            await transport.lose()
            try await waitFor(.reconnecting, runtime)
            #expect(sleep.waits.isEmpty)
            await runtime.reconnect()
            #expect(await runtime.state() == .running)
        }
        #expect(await transport.starts == 2)
    }

    @Test("A first connect that fails is thrown and not retried")
    func reconnectFirstConnectFails() async throws {
        let transport = LossyTransport()
        let sleep = ManualSleep()
        await transport.refuseStarts(1)
        await #expect(throws: AxolotyError.self) { try await withReconnect(transport, sleep) { _ in } }
        #expect(sleep.waits.isEmpty)
        #expect(await transport.starts == 1)
    }

    @Test("A request that the loss ended is not sent again")
    func reconnectDoesNotResendRequests() async throws {
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try makeDefinition(), transport: transport)
        let sleep = ManualSleep()
        try await runtime.withRunning(hooks: RuntimeStartHooks(reconnectTiming: sleep.timing)) { running in
            let request = RuntimeScopedRequest<[UInt8]>.call(operation: "device.read", payload: Array("{}".utf8))
            let call = Task { try await running.first(request, deadline: .now + .seconds(20)) }
            func calls() async -> Int { await transport.publications().count { routeEventType($0.route) == "CLL" } }
            try await waitUntil("request sent") { await calls() == 1 }
            await transport.reportFailure()
            await #expect(throws: RuntimeRequestError.disconnected) { _ = try await call.value }
            try await sleep.end(1)
            try await waitFor(.running, running)
            #expect(await calls() == 1)
        }
    }

    @Test("A runtime started with a policy reconnects by itself and reports its states")
    func startWithReconnect() async throws {
        let transport = LossyTransport()
        let sleep = ManualSleep()
        let runtime = AxolotyRuntime(definition: try makeDefinition(), transport: transport)
        var states = await runtime.states().makeAsyncIterator()
        #expect(await states.next() == .initialized)
        try await runtime.start(reconnect: .backoff(), timing: sleep.timing)
        #expect(await states.next() == .running)
        await transport.refuseStarts(1)
        await transport.lose()
        try await waitUntil("first wait") { sleep.waits.count == 1 }
        #expect(await states.next() == .reconnecting)
        // Each reader has its own stream, which starts with the present state.
        var late = await runtime.states().makeAsyncIterator()
        #expect(await late.next() == .reconnecting)
        try await sleep.end(1)
        try await sleep.end(2)
        #expect(await states.next() == .running)
        #expect(await late.next() == .running)
        #expect(await transport.starts == 3)

        await runtime.stop()
        #expect(await states.next() == .stopped)
        #expect(await states.next() == nil)
        await runtime.close()
        var ended = await runtime.states().makeAsyncIterator()
        #expect(await ended.next() == .closed)
        #expect(await ended.next() == nil)
        await #expect(throws: AxolotyError.self) { try await runtime.start(reconnect: .backoff()) }
    }

    @Test("The first connection of a start with a policy is not retried")
    func startWithReconnectFailure() async throws {
        let transport = LossyTransport()
        await transport.refuseStarts(1)
        let sleep = ManualSleep()
        let runtime = AxolotyRuntime(definition: try makeDefinition(), transport: transport)
        var states = await runtime.states().makeAsyncIterator()
        await #expect(throws: AxolotyError.self) {
            try await runtime.start(reconnect: .backoff(), timing: sleep.timing)
        }
        // A close after the failure does not hide it from a slow reader.
        await runtime.close()
        #expect(await states.next() == .failed)
        #expect(await states.next() == nil)
        #expect(sleep.waits.isEmpty)
        #expect(await transport.starts == 1)
    }
}
