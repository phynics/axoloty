// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
@testable import AxolotyMQTT
import AxolotyTestBroker
import AxolotyTestSupport
import AxolotyWire
import Foundation
import Testing

private let namespace = "idle"

/// The broker keeps the connection open but stops answering, as after a power
/// loss or a network cut.
extension InProcessBrokerBindingTests {
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1))
    )
    func anIdleRuntimeNoticesASilentBroker() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let runtime = try makeRuntime(port: port, operationTimeoutMS: 500)
        try await runtime.start()

        broker.setAnswers(subscriptions: false, pings: false)
        try await waitUntil("the connection loss") { await runtime.state() == .reconnecting }
        try await Task.sleep(for: .milliseconds(800))
        #expect(await runtime.diagnosticsSnapshot().transportFailures == 1)

        broker.setAnswers(subscriptions: true, pings: true)
        await runtime.reconnect()
        #expect(await runtime.state() == .running)
        await runtime.close()
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1))
    )
    func publicationsDoNotHideASilentBroker() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let runtime = try makeRuntime(port: port, operationTimeoutMS: 500, pingIntervalMS: 500)
        try await runtime.start()

        broker.setAnswers(subscriptions: false, pings: false)
        try await waitUntil("the connection loss", timeout: .seconds(10)) {
            _ = await runtime.publish(.channel(identifier: "busy", payload: Array(#"{"privateData":{"n":1}}"#.utf8)))
            return await runtime.state() == .reconnecting
        }
        await runtime.close()
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1))
    )
    func withRunningReplacesAnIdleConnectionToASilentBroker() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let runtime = try makeRuntime(port: port, operationTimeoutMS: 500)
        let policy = RuntimeReconnectPolicy.backoff(initial: .milliseconds(20), maximum: .milliseconds(100))

        try await runtime.withRunning(reconnect: policy) { runtime in
            let first = try #require(broker.connections().first)
            broker.setAnswers(subscriptions: false, pings: false)
            try await waitUntil("the connection loss") { await runtime.diagnosticsSnapshot().reconnects >= 1 }

            broker.setAnswers(subscriptions: true, pings: true)
            try await waitUntil("the reconnect", timeout: .seconds(15)) { await runtime.state() == .running }
            #expect(broker.connections().last?.id != first.id)
            #expect(await runtime.publish(
                .channel(identifier: "later", payload: Array(#"{"privateData":{"n":2}}"#.utf8))
            ) == .accepted)
            try await waitUntil("a publication on the new connection") {
                broker.publishedFrames().contains { $0.topic.contains("/CHN:later/") }
            }
        }
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1)),
        arguments: [UInt32(0), 200]
    )
    func anIdleConnectionToAnAnsweringBrokerStaysOpen(pingAnswerDelayMS: UInt32) async throws {
        var configuration = TestMQTTBroker.Configuration()
        configuration.pingAnswerDelayMS = pingAnswerDelayMS
        let broker = TestMQTTBroker(configuration: configuration)
        let port = try broker.start()
        defer { broker.stop() }
        let runtime = try makeRuntime(port: port, operationTimeoutMS: 5_000)
        try await runtime.start()
        let connections = broker.connections()

        try await waitUntil("several keepalive pings", timeout: .seconds(15)) { broker.receivedPings >= 5 }
        #expect(await runtime.state() == .running)
        #expect(await runtime.diagnosticsSnapshot().transportFailures == 0)
        #expect(broker.connections() == connections)
        await runtime.close()
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1))
    )
    func anUnansweredPingIsReportedOnceAndEndsTheSession() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let binding = try makeIdleBinding(port: port, operationTimeoutMS: 500)
        let counters = RuntimeTransportDiagnostics()
        await binding.setDiagnostics(counters)
        try await binding.start(receive: { _ in }, lastWill: nil)
        try await binding.activateProfileInterest(namespace: namespace)
        let connection = try #require(broker.connections().first)

        broker.setAnswers(subscriptions: false, pings: false)
        try await waitUntil("the loss report") { counters.snapshot().sessionFailures == 1 }
        // The lost broker cannot acknowledge, so a reconnect must not wait for it.
        await #expect(throws: AxolotyError.self) {
            try await binding.deactivateProfileInterest(namespace: namespace)
        }
        #expect(broker.subscriptions().count == 2)

        try broker.injectDisconnect(connectionID: connection.id)
        try await Task.sleep(for: .milliseconds(800))
        #expect(counters.snapshot().sessionFailures == 1)
        await binding.stop()
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1))
    )
    func aPingOfAStoppedConnectionIsNotReported() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let binding = try makeIdleBinding(port: port, operationTimeoutMS: 2_000)
        let counters = RuntimeTransportDiagnostics()
        await binding.setDiagnostics(counters)
        // The first ping gets no answer, and no other ping follows it.
        broker.setAnswers(subscriptions: true, pings: false)
        try await binding.start(receive: { _ in }, lastWill: nil)
        try await waitUntil("an unanswered ping") { broker.receivedPings == 1 }
        await binding.stop()
        broker.setAnswers(subscriptions: true, pings: true)
        try await binding.start(receive: { _ in }, lastWill: nil)

        try await Task.sleep(for: .milliseconds(2_300))
        #expect(counters.snapshot().sessionFailures == 0)
        #expect(broker.connections().count == 1)
        await binding.stop()
    }

    private func makeRuntime(
        port: Int, operationTimeoutMS: UInt32, pingIntervalMS: Int64 = 50
    ) throws -> AxolotyRuntime {
        AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: .zero, namespace: namespace).finish(),
            transport: try makeIdleBinding(
                port: port, operationTimeoutMS: operationTimeoutMS, pingIntervalMS: pingIntervalMS
            )
        )
    }

    private func makeIdleBinding(
        port: Int, operationTimeoutMS: UInt32, pingIntervalMS: Int64 = 50
    ) throws -> MQTTBinding {
        let configuration = try MQTTBindingConfiguration(
            host: "127.0.0.1", port: UInt16(port), operationTimeoutMS: operationTimeoutMS
        )
        let delegate = RuntimeMQTTDelegate()
        return MQTTBinding(
            configuration: configuration,
            client: try RuntimeMQTTClient(
                configuration: configuration, delegate: delegate, pingIntervalMS: pingIntervalMS
            ),
            delegate: delegate
        )
    }
}
