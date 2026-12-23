// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyMQTT
import AxolotyTestBroker
import AxolotyWire
import Foundation
import Testing

private let namespace = "departures"
private let observerID = UUID16(parsing: "66666666-6666-4666-8666-666666666666")!
private let peerID = UUID16(parsing: "77777777-7777-4777-8777-777777777777")!

extension InProcessBrokerBindingTests {
    @Test(
        .enabled(if: ProcessInfo.processInfo.environment["WIRE_MQTT_BINDING_NETWORK_LIVE"] != "1"),
        .timeLimit(.minutes(1))
    )
    func aLastWillIsADeparture() async throws {
        let broker = TestMQTTBroker()
        let port = try broker.start()
        defer { broker.stop() }
        let observer = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: observerID, namespace: namespace).finish(),
            transport: try makeDepartureBinding(port: port)
        )
        let identity = try RuntimeIdentity(id: peerID, name: "peer")
        let peer = AxolotyRuntime(
            definition: try RuntimeBuilder(identity: identity, namespace: namespace).finish(),
            transport: try makeDepartureBinding(port: port)
        )
        try await observer.start()
        let observerConnections = Set(broker.connections().map(\.id))

        let departure = try await observer.observeDepartures(overflow: .lossSensitive(capacity: 4)) { events in
            try await peer.start()
            let connection = try #require(broker.connections().first { !observerConnections.contains($0.id) })
            try broker.injectDisconnect(connectionID: connection.id)
            var iterator = events.makeAsyncIterator()
            return try #require(await iterator.next())
        }
        #expect(departure.context.sourceID == peerID)
        #expect(departure.context.provenance == .transport)
        #expect(try departure.get().objectIDs == [peerID])
        await peer.close()
        await observer.close()
    }
}

private func makeDepartureBinding(port: Int) throws -> MQTTBinding {
    try MQTTBinding(configuration: MQTTBindingConfiguration(host: "127.0.0.1", port: UInt16(port)))
}
