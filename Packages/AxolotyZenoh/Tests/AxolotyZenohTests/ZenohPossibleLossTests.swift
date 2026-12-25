// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Axoloty
@testable import AxolotyZenoh
import Testing

private let second: UInt64 = 1_000_000_000

@Suite("Zenoh possible loss")
struct ZenohPossibleLossTests {
    private let session = RecordingZenohSession()
    private let now = NanosecondTestClock()
    private let counters = RuntimeTransportDiagnostics()

    @Test("a lost router may have lost the publications of the last 30 seconds")
    func lostRouter() async throws {
        let binding = try await startBinding()
        now.advance(by: 100 * second)
        try await publish(5, on: binding)
        now.advance(by: 40 * second)
        try await publish(3, on: binding)
        now.advance(by: 20 * second)
        try await publish(2, on: binding)
        #expect(counters.snapshot().possiblyLostFrames == 0)

        loseRouter(binding)
        #expect(counters.snapshot().possiblyLostFrames == 5)
        // The router is still away, so Zenoh keeps none of these.
        try await publish(4, on: binding)
        #expect(counters.snapshot().possiblyLostFrames == 9)

        session.connectedRouters = 1
        _ = binding.drainReceiveQueues()
        try await publish(1, on: binding)
        #expect(counters.snapshot().possiblyLostFrames == 9)
        loseRouter(binding)
        #expect(counters.snapshot().possiblyLostFrames == 10)
        await binding.stop()
        #expect(counters.snapshot().possiblyLostFrames == 10)
    }

    @Test("a router that is back before the next poll may have lost publications")
    func replacedConnection() async throws {
        let binding = try await startBinding()
        try await publish(3, on: binding)
        session.lostRouters += 1
        _ = binding.drainReceiveQueues()
        #expect(counters.snapshot().possiblyLostFrames == 3)
        #expect(counters.snapshot().sessionFailures == 0)

        try await publish(2, on: binding)
        #expect(counters.snapshot().possiblyLostFrames == 3)
        session.lostRouters += 1
        await binding.stop()
        #expect(counters.snapshot().possiblyLostFrames == 5)
    }

    @Test("a publication that waited while the router was replaced may be lost")
    func routerReplacedDuringAPublication() async throws {
        let binding = try await startBinding()
        let gate = session.holdNextPublication()
        async let waiting: Void = publish(1, on: binding)
        #expect(await gate.waitUntilEntered())
        session.lostRouters += 1
        _ = binding.drainReceiveQueues()
        #expect(counters.snapshot().possiblyLostFrames == 0)
        gate.release()
        try await waiting
        #expect(counters.snapshot().possiblyLostFrames == 1)
        await binding.stop()
        #expect(counters.snapshot().possiblyLostFrames == 1)
    }

    @Test("a clean stop reports no loss, and a new session starts at zero")
    func cleanStop() async throws {
        let binding = try await startBinding()
        try await publish(3, on: binding)
        await binding.stop()
        #expect(counters.snapshot().possiblyLostFrames == 0)

        try await binding.start(receive: { _ in }, lastWill: nil)
        _ = binding.drainReceiveQueues()
        loseRouter(binding)
        #expect(counters.snapshot().possiblyLostFrames == 0)
        await binding.stop()
    }

    @Test("a stop just after the router left reports the loss")
    func stopBeforeTheReport() async throws {
        let binding = try await startBinding()
        try await publish(3, on: binding)
        session.connectedRouters = 0
        _ = binding.drainReceiveQueues()
        #expect(counters.snapshot().possiblyLostFrames == 0)
        await binding.stop()
        #expect(counters.snapshot().possiblyLostFrames == 3)
    }

    @Test("peer mode has no router and reports no loss")
    func peerMode() async throws {
        let binding = try await startBinding(mode: .peer)
        try await publish(3, on: binding)
        loseRouter(binding)
        await binding.stop()
        #expect(counters.snapshot().possiblyLostFrames == 0)
    }

    private func startBinding(mode: ZenohBindingMode = .client) async throws -> ZenohBinding {
        let now = now
        let binding = ZenohBinding(
            configuration: try ZenohBindingConfiguration(mode: mode),
            session: session,
            clock: { 0 },
            receivePumpIntervalNanoseconds: 60 * second,
            monotonicNowNanoseconds: { now.value },
            routerLossDebounceNanoseconds: second
        )
        await binding.setDiagnostics(counters)
        try await binding.start(receive: { _ in }, lastWill: nil)
        session.connectedRouters = 1
        _ = binding.drainReceiveQueues()
        return binding
    }

    private func publish(_ count: Int, on binding: ZenohBinding) async throws {
        for _ in 0 ..< count {
            try await binding.perform(.publish(RuntimeOutboundMessage(
                route: "axoloty/1/loss/CHN:n/00000000-0000-4000-8000-000000000001", payload: [0xA0]
            )))
        }
    }

    private func loseRouter(_ binding: ZenohBinding) {
        session.connectedRouters = 0
        _ = binding.drainReceiveQueues()
        now.advance(by: second)
        _ = binding.drainReceiveQueues()
    }
}
#endif
