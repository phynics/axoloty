// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
import AxolotyMQTT
import AxolotyTestBroker
import AxolotyTestSupport
import AxolotyWire
import Foundation
import Testing

extension InProcessBrokerBindingTests {
    /// The runtime takes nothing for a while. The binding then stops reading, so
    /// the broker keeps what does not fit.
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1))
    )
    func aBurstDuringAShortStallIsHeldBack() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let runtime = try makeBurstRuntime(port: port)
        try await runtime.withRunning { runtime in
            let received = await runtime.executor.holdUntilReceived(128, andFor: 0.5) { injectBurst(400, into: broker) }
            #expect(received)
            let deadline = ContinuousClock.now + .seconds(20)
            while await runtime.diagnosticsSnapshot().receivedFrames < 400, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            let snapshot = await runtime.diagnosticsSnapshot()
            #expect(snapshot.receivedFrames == 400)
            #expect(snapshot.ingressSaturation == 0)
            #expect(await runtime.state() == .running)
        }
    }

    /// The binding holds messages back for 2 seconds at most, because its sends
    /// and pings wait too. This test stops the runtime for longer.
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1))
    )
    func aBurstDuringALongStallEndsTheRuntime() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let runtime = try makeBurstRuntime(port: port)
        let error = await #expect(throws: AxolotyError.self) {
            try await runtime.withRunning { runtime in
                let received = await runtime.executor.holdUntilReceived(258) { injectBurst(400, into: broker) }
                #expect(received)
                try await Task.sleep(for: .seconds(30))
            }
        }
        guard case .runtime(code: .capacityExceeded, _) = error else {
            Issue.record("unexpected error: \(String(describing: error))")
            return
        }
        #expect(await runtime.diagnosticsSnapshot().ingressSaturation == 1)
    }

    private func makeBurstRuntime(port: Int) throws -> AxolotyRuntime {
        AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: .zero, namespace: "burst").finish(),
            transport: try MQTTBinding(configuration: MQTTBindingConfiguration(
                host: "127.0.0.1", port: UInt16(port)
            ))
        )
    }
}

private func injectBurst(_ count: Int, into broker: TestMQTTBroker) {
    for _ in 0..<count {
        broker.injectPublication(
            topic: "coaty/3/burst/CHN:burst/00000000-0000-4000-8000-000000000901",
            payload: Array(#"{"privateData":{}}"#.utf8)
        )
    }
}

private extension ProtocolExecutor {
    /// Runs `send`, then blocks the executor until the transport has received
    /// `count` messages and `seconds` more have passed.
    ///
    /// - Returns: `false` when they did not arrive within 10 seconds.
    func holdUntilReceived(
        _ count: UInt64, andFor seconds: TimeInterval = 0, after send: @Sendable () -> Void
    ) -> Bool {
        send()
        let deadline = ContinuousClock.now + .seconds(10)
        while transportDiagnostics.snapshot().receivedFrames < count {
            guard ContinuousClock.now < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.001)
        }
        Thread.sleep(forTimeInterval: seconds)
        return true
    }
}
