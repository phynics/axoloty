// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
@testable import AxolotyMQTT
import AxolotyTestBroker
import AxolotyTestSupport
import AxolotyWire
import Foundation
import Testing

private let namespace = "stuck"
private let payloadLimit = 8 * 1024 * 1024

/// The broker keeps the connection open but stops reading, so a large frame
/// stays in the client.
extension InProcessBrokerBindingTests {
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1))
    )
    func closeReturnsWhenTheBrokerDoesNotReadASend() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let limits = try RuntimeHostedLimits(maximumPayloadBytes: payloadLimit)
        let runtime = AxolotyRuntime(
            definition: try RuntimeBuilder(
                sourceID: .zero, namespace: namespace,
                capacities: RuntimeCapacities(hosted: limits, base: try RuntimeCapacities())
            ).finish(),
            transport: try MQTTBinding(configuration: try stuckSendConfiguration(port: port))
        )
        await runtime.executor.setShutdownDeadline(.seconds(1))
        try await runtime.start()
        var diagnostics = await runtime.diagnostics().makeAsyncIterator()

        broker.setReading(false)
        for _ in 0 ..< 3 {
            #expect(await runtime.publish(.channel(identifier: "large", payload: largePayload())) == .accepted)
        }
        try await withTimeout("the close", timeout: .seconds(15)) { await runtime.close() }

        #expect(await runtime.state() == .closed)
        // Without this diagnostic, the socket buffers took every frame.
        let diagnostic = try await nextValue(&diagnostics)
        #expect(diagnostic.kind == .transportFailed)
        #expect(diagnostic.detail.hasPrefix("stop closed the transport with"))
        broker.setReading(true)
        try await waitUntil("the end of the connection") { broker.connections().isEmpty }
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1))
    )
    func aBindingConnectsAgainAfterItStopsAStuckSend() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let binding = try MQTTBinding(configuration: try stuckSendConfiguration(port: port))
        try await binding.start(receive: { _ in }, lastWill: nil)

        broker.setReading(false)
        let send = Task {
            for _ in 0 ..< 3 {
                try await binding.perform(.publish(RuntimeOutboundMessage(
                    route: "stuck/large", payload: largePayload(), maximumPayloadBytes: payloadLimit
                )))
            }
        }
        // The socket buffers cannot take all three frames.
        try await Task.sleep(for: .milliseconds(500))
        try await withTimeout("the stop", timeout: .seconds(10)) { await binding.stop() }
        await #expect(throws: AxolotyError.self) { try await send.value }

        broker.setReading(true)
        try await waitUntil("the end of the connection") { broker.connections().isEmpty }

        let received = RuntimeTransportDiagnostics()
        await binding.setDiagnostics(received)
        try await binding.start(receive: { _ in }, lastWill: nil)
        try await binding.activateProfileInterest(namespace: namespace)
        let route = "coaty/3/\(namespace)/CHN:later/77777777-7777-4777-8777-777777777777"
        try await binding.perform(.publish(RuntimeOutboundMessage(route: route, payload: Array("{}".utf8))))
        try await waitUntil("a publication on the new connection") {
            broker.publishedFrames().contains { $0.topic == route }
        }
        // The new client must receive, and must report the end of its connection.
        try await waitUntil("the received publication") { received.snapshot().receivedFrames == 1 }
        for connection in broker.connections() { try? broker.injectDisconnect(connectionID: connection.id) }
        try await waitUntil("the loss report") { received.snapshot().sessionFailures == 1 }
        await binding.stop()
    }

    private func stuckSendConfiguration(port: Int) throws -> MQTTBindingConfiguration {
        try MQTTBindingConfiguration(
            maximumPayloadBytes: payloadLimit,
            base: try MQTTBindingConfiguration(host: "127.0.0.1", port: UInt16(port))
        )
    }
}

private extension ProtocolExecutor {
    func setShutdownDeadline(_ deadline: Duration) { shutdownDeadline = deadline }
}

private func largePayload() -> [UInt8] {
    Array(#"{"privateData":{"text":""#.utf8)
        + [UInt8](repeating: UInt8(ascii: "a"), count: payloadLimit - 1_024)
        + Array(#""}}"#.utf8)
}
