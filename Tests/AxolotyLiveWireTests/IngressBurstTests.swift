// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
import AxolotyMQTT
import AxolotyTestBroker
import AxolotyTestSupport
import AxolotyWire
import Foundation
import Testing

extension InProcessBrokerBindingTests {
    /// MQTT does not hold messages back. How many a runtime survives depends on
    /// how fast it takes them, so this test stops the runtime from taking any.
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1))
    )
    func aBurstAboveTheIngressLimitEndsTheRuntime() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let runtime = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: .zero, namespace: "burst").finish(),
            transport: try MQTTBinding(configuration: MQTTBindingConfiguration(
                host: "127.0.0.1", port: UInt16(port)
            ))
        )
        let error = await #expect(throws: AxolotyError.self) {
            try await runtime.withRunning { runtime in
                let received = await runtime.executor.holdUntilReceived(258) {
                    for _ in 0..<400 {
                        broker.injectPublication(
                            topic: "coaty/3/burst/CHN:burst/00000000-0000-4000-8000-000000000901",
                            payload: Array(#"{"privateData":{}}"#.utf8)
                        )
                    }
                }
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
}

private extension ProtocolExecutor {
    /// Runs `send`, then blocks the executor until the transport has received
    /// `count` messages.
    ///
    /// - Returns: `false` when they did not arrive within 10 seconds.
    func holdUntilReceived(_ count: UInt64, after send: @Sendable () -> Void) -> Bool {
        send()
        let deadline = ContinuousClock.now + .seconds(10)
        while transportDiagnostics.snapshot().receivedFrames < count {
            guard ContinuousClock.now < deadline else { return false }
            Thread.sleep(forTimeInterval: 0.001)
        }
        return true
    }
}
