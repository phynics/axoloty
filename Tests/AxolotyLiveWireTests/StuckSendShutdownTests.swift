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
private let ordinarySizes = [64 * 1024, 512 * 1024]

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

    /// The payload sizes of an ordinary application. The number of frames that
    /// fit in the socket buffers depends on the machine, so each test fills them.
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1)), arguments: ordinarySizes
    )
    func stopReturnsAtOrdinarySizes(size: Int) async throws {
        let broker = TestMQTTBroker()
        let runtime = try makeOrdinaryRuntime(port: try broker.start())
        defer { broker.stop() }
        try await runtime.start()
        try await fillUntilStuck(runtime, broker: broker, size: size)

        let start = ContinuousClock.now
        try await withTimeout("the stop", timeout: .seconds(15)) { await runtime.stop() }
        print("stuck send: size=\(size) stop=\(ContinuousClock.now - start)")
        await runtime.close()
    }

    /// Unread data alone does not hold up a reconnect. A frame must be stuck.
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1)), arguments: ordinarySizes
    )
    func reconnectReturnsWhenTheSocketTookEveryFrame(size: Int) async throws {
        let broker = TestMQTTBroker()
        let runtime = try makeOrdinaryRuntime(port: try broker.start())
        defer { broker.stop() }
        try await runtime.start()
        let written = await runtime.diagnosticsSnapshot().publishedFrames
        broker.setReading(false)
        #expect(await runtime.publish(.channel(identifier: "ordinary", payload: payload(of: size))) == .accepted)
        try await waitUntil("the write") { await runtime.diagnosticsSnapshot().publishedFrames > written }

        let start = ContinuousClock.now
        try await withTimeout("the reconnect", timeout: .seconds(10)) { await runtime.reconnect() }
        print("one unread frame: size=\(size) reconnect=\(ContinuousClock.now - start)")
        #expect(await runtime.state() == .running)
        await runtime.close()
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1)), arguments: ordinarySizes
    )
    func reconnectWaitsForAStuckSend(size: Int) async throws {
        let broker = TestMQTTBroker()
        let runtime = try makeOrdinaryRuntime(port: try broker.start())
        defer { broker.stop() }
        try await runtime.start()
        let written = try await fillUntilStuck(runtime, broker: broker, size: size)

        let reconnect = Task { await runtime.reconnect() }
        await withKnownIssue("#1249: reconnect() waits until the broker reads") {
            try await withTimeout("the reconnect", timeout: .seconds(10)) { await reconnect.value }
        }
        try await expectRunningAfterReading(runtime, broker: broker, written: written)
        await reconnect.value
        await runtime.close()
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1)), arguments: ordinarySizes
    )
    func withRunningWaitsForAStuckSend(size: Int) async throws {
        let broker = TestMQTTBroker()
        // The first ping must come after the buffers are full.
        let runtime = try makeOrdinaryRuntime(port: try broker.start(), pingIntervalMS: 5_000)
        defer { broker.stop() }
        let policy = RuntimeReconnectPolicy.backoff(initial: .milliseconds(20), maximum: .milliseconds(100))
        try await runtime.withRunning(reconnect: policy) { runtime in
            let written = try await fillUntilStuck(runtime, broker: broker, size: size)
            try await waitUntil("the loss", timeout: .seconds(10)) { await runtime.state() == .reconnecting }

            await withKnownIssue("#1249: the automatic reconnect waits until the broker reads") {
                try await waitUntil("the reconnect", timeout: .seconds(10)) { await runtime.state() == .running }
            }
            try await expectRunningAfterReading(runtime, broker: broker, written: written)
        }
    }

    /// Stops the reads of the broker and publishes until a frame is stuck.
    ///
    /// - Returns: The number of frames that the runtime has written.
    @discardableResult
    private func fillUntilStuck(_ runtime: AxolotyRuntime, broker: TestMQTTBroker, size: Int) async throws -> UInt64 {
        broker.setReading(false)
        let first = await runtime.diagnosticsSnapshot().publishedFrames
        var written = first
        let payload = payload(of: size)
        while Int(written - first) * size < 64 * 1024 * 1024 {
            try #require(await runtime.publish(.channel(identifier: "ordinary", payload: payload)) == .accepted)
            let before = written
            do {
                try await waitUntil("a write", timeout: .seconds(2), pollInterval: .milliseconds(1)) {
                    await runtime.diagnosticsSnapshot().publishedFrames > before
                }
            } catch is AsyncWaitTimeoutError {
                try #require(await runtime.state() == .running)
                print("stuck send: size=\(size) written=\(Int(written - first) * size)")
                return written
            }
            written = await runtime.diagnosticsSnapshot().publishedFrames
        }
        throw AxolotyError.invalidArgument(argument: "size", reason: "the socket buffers took 64 MiB")
    }

    /// Shows that the stuck frame alone held up the reconnect.
    private func expectRunningAfterReading(
        _ runtime: AxolotyRuntime, broker: TestMQTTBroker, written: UInt64
    ) async throws {
        try #require(await runtime.diagnosticsSnapshot().publishedFrames == written, "the frame was only slow")
        broker.setReading(true)
        try await waitUntil("the reconnect after the read", timeout: .seconds(15)) {
            await runtime.state() == .running
        }
    }

    private func makeOrdinaryRuntime(port: Int, pingIntervalMS: Int64 = 25_000) throws -> AxolotyRuntime {
        let configuration = try MQTTBindingConfiguration(
            maximumPayloadBytes: payloadLimit,
            base: try MQTTBindingConfiguration(host: "127.0.0.1", port: UInt16(port), operationTimeoutMS: 500)
        )
        let delegate = RuntimeMQTTDelegate()
        let limits = try RuntimeHostedLimits(maximumPayloadBytes: payloadLimit)
        return AxolotyRuntime(
            definition: try RuntimeBuilder(
                sourceID: .zero, namespace: namespace,
                capacities: RuntimeCapacities(hosted: limits, base: try RuntimeCapacities())
            ).finish(),
            transport: MQTTBinding(
                configuration: configuration,
                client: try RuntimeMQTTClient(
                    configuration: configuration, delegate: delegate, pingIntervalMS: pingIntervalMS
                ),
                delegate: delegate
            )
        )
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

private func largePayload() -> [UInt8] { payload(of: payloadLimit - 1_024) }

/// A Channel payload of exactly `size` bytes.
private func payload(of size: Int) -> [UInt8] {
    let prefix = Array(#"{"privateData":{"text":""#.utf8), suffix = Array(#""}}"#.utf8)
    return prefix + [UInt8](repeating: UInt8(ascii: "a"), count: size - prefix.count - suffix.count) + suffix
}
