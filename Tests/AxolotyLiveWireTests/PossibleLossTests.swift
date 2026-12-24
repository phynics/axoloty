// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
@testable import AxolotyMQTT
import AxolotyTestBroker
import AxolotyTestSupport
import AxolotyWire
import Foundation
import Testing

/// A lost connection can take the last publications with it. The runtime reports
/// how many it may have lost.
extension InProcessBrokerBindingTests {
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1))
    )
    func aSilentBrokerMayHaveLostTheUnconfirmedPublications() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let runtime = try makeLossRuntime(port: port, pingIntervalMS: 50)
        try await runtime.start()
        var diagnostics = await runtime.diagnostics().makeAsyncIterator()
        try await publishAndWait(2, on: runtime)
        // Several pings are answered in this time, and confirm the two.
        try await Task.sleep(for: .milliseconds(400))

        broker.setAnswers(subscriptions: false, pings: false)
        try await publishAndWait(3, on: runtime)
        try await waitUntil("the connection loss") { await runtime.state() == .reconnecting }
        #expect(await runtime.diagnosticsSnapshot().possiblyLostFrames == 3)
        let diagnostic = try await nextValue(&diagnostics)
        #expect(diagnostic.kind == .transportFailed)
        #expect(diagnostic.detail.hasSuffix("(up to 3 sent messages may be lost)"))

        broker.setAnswers(subscriptions: true, pings: true)
        await runtime.reconnect()
        #expect(await runtime.state() == .running)
        await runtime.close()
        #expect(await runtime.diagnosticsSnapshot().possiblyLostFrames == 3)
    }

    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1))
    )
    func aClosedConnectionMayHaveLostPublicationsButACleanStopHasNot() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let runtime = try makeLossRuntime(port: port, pingIntervalMS: 60_000)
        try await runtime.start()
        try await publishAndWait(4, on: runtime)
        await runtime.reconnect()
        #expect(await runtime.state() == .running)
        #expect(await runtime.diagnosticsSnapshot().possiblyLostFrames == 0)

        try await publishAndWait(2, on: runtime)
        for connection in broker.connections() { try? broker.injectDisconnect(connectionID: connection.id) }
        try await waitUntil("the connection loss") { await runtime.state() == .reconnecting }
        #expect(await runtime.diagnosticsSnapshot().possiblyLostFrames == 2)

        await runtime.reconnect()
        #expect(await runtime.state() == .running)
        try await publishAndWait(1, on: runtime)
        await runtime.close()
        #expect(await runtime.diagnosticsSnapshot().possiblyLostFrames == 2)
    }

    private func publishAndWait(_ count: Int, on runtime: AxolotyRuntime) async throws {
        let target = await runtime.diagnosticsSnapshot().publishedFrames + UInt64(count)
        for _ in 0 ..< count {
            #expect(await runtime.publish(
                .channel(identifier: "loss", payload: Array(#"{"privateData":{"n":1}}"#.utf8))
            ) == .accepted)
        }
        try await waitUntil("the writes", pollInterval: .milliseconds(5)) {
            await runtime.diagnosticsSnapshot().publishedFrames >= target
        }
    }

    private func makeLossRuntime(port: Int, pingIntervalMS: Int64) throws -> AxolotyRuntime {
        let configuration = try MQTTBindingConfiguration(
            host: "127.0.0.1", port: UInt16(port), operationTimeoutMS: 1_000
        )
        let delegate = RuntimeMQTTDelegate()
        return AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: .zero, namespace: "loss").finish(),
            transport: MQTTBinding(
                configuration: configuration,
                client: try RuntimeMQTTClient(
                    configuration: configuration, delegate: delegate, pingIntervalMS: pingIntervalMS
                ),
                delegate: delegate
            )
        )
    }
}
