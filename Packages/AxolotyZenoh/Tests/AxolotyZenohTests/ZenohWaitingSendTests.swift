// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Axoloty
@testable import AxolotyZenoh
import Foundation
import Testing

/// Zenoh waits up to 5 seconds when it sends to a router that does not read.
@Suite("Zenoh send that waits", .timeLimit(.minutes(1)))
struct ZenohWaitingSendTests {
    private let session = RecordingZenohSession()
    private let frames = FrameCounter()

    @Test("the binding receives while a send waits")
    func receives() async throws {
        let binding = try await startBinding()
        let gate = session.holdNextPublication()
        async let waiting: Void = publish(on: binding)
        #expect(await gate.waitUntilEntered())
        session.enqueuePublication(route: Self.route, payload: [0xA0])

        #expect(await drains(binding, within: .seconds(2)))
        #expect(frames.count == 1)
        gate.release()
        try await waiting
        await binding.stop()
    }

    @Test("a stop closes the session after the send has ended")
    func stopWaits() async throws {
        let binding = try await startBinding()
        let gate = session.holdNextPublication()
        async let waiting: Void = publish(on: binding)
        #expect(await gate.waitUntilEntered())
        async let stopped: Void = binding.stop()
        try await Task.sleep(for: .milliseconds(100))
        #expect(!session.operations.contains(.close))
        gate.release()
        try await waiting
        await stopped
        #expect(session.operations.suffix(2) == [.publish(Array(Self.route.utf8), [0xA0]), .close])
        await #expect(throws: AxolotyError.self) { try await publish(on: binding) }
    }

    private static let route = "axoloty/1/wait/CHN:n/00000000-0000-4000-8000-000000000001"

    private func startBinding() async throws -> ZenohBinding {
        let binding = ZenohBinding(
            configuration: try ZenohBindingConfiguration(),
            session: session,
            clock: { 0 },
            receivePumpIntervalNanoseconds: 60_000_000_000
        )
        try await binding.start(receive: { [frames] _ in frames.add() }, lastWill: nil)
        try await binding.activateProfileInterest(namespace: "wait")
        return binding
    }

    /// Drains on another thread, so that a failure does not hang the test.
    private func drains(_ binding: ZenohBinding, within limit: DispatchTimeInterval) async -> Bool {
        let isDrained = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            _ = binding.drainReceiveQueues()
            isDrained.signal()
        }
        return await isDrained.signalled(within: limit)
    }

    private func publish(on binding: ZenohBinding) async throws {
        try await binding.perform(.publish(RuntimeOutboundMessage(route: Self.route, payload: [0xA0])))
    }
}

private final class FrameCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int { lock.withLock { value } }
    func add() { lock.withLock { value += 1 } }
}
#endif
