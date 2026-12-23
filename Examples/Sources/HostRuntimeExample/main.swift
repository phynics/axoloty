// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyMQTT
import AxolotyWire
import Foundation

@main
struct HostRuntimeExample {
    private enum ExampleError: Error {
        case receiveTimeout
        case unexpectedEvent
    }

    private struct Count: Codable, Sendable, Equatable {
        let count: Int
    }

    static func main() async throws {
        if CommandLine.arguments.contains("--help") {
            print("Usage: HostRuntimeExample [--operations] (requires a local MQTT broker on port 1883)")
            return
        }
        if CommandLine.arguments.contains("--operations") {
            try await SensorExample.run()
            return
        }

        let namespace = "example-\(UUID().uuidString.lowercased())"
        let senderID = UUID16(UUID())
        let receiverID = UUID16(UUID())
        let broker = try MQTTBindingConfiguration(host: "127.0.0.1")
        let channel = try RuntimeChannelContract<SensorExample.Thermometer, Count>(
            identifier: "example-count", object: .json(), privateData: .json()
        )
        let sensor = SensorExample.Thermometer(objectId: UUID16(UUID()), name: "counter")
        let sender = AxolotyRuntime(
            definition: try RuntimeBuilder(
                identity: RuntimeIdentity(id: senderID, name: "example-sender"), namespace: namespace
            ).finish(),
            transport: try MQTTBinding(configuration: broker)
        )
        let receiver = AxolotyRuntime(
            definition: try RuntimeBuilder(
                identity: RuntimeIdentity(id: receiverID, name: "example-receiver"), namespace: namespace
            ).finish(),
            transport: try MQTTBinding(configuration: broker)
        )

        try await receiver.withRunning { receiver in
            try await receiver.observe(channel, overflow: .lossSensitive(capacity: 4)) { events in
                try await sender.withRunning { sender in
                    try await sender.publish(channel.publication(sensor, privateData: Count(count: 42)))
                    let received = try await firstEvent(of: events)
                    let value = try received.get()
                    guard received.context.provenance == .transport,
                          received.context.sourceID == senderID,
                          value.object == sensor, value.privateData == Count(count: 42) else {
                        throw ExampleError.unexpectedEvent
                    }
                    print("Receiver verified the sender and Channel values over MQTT.")
                }
            }
        }
    }

    private static func firstEvent<Value: Sendable>(
        of events: RuntimeTypedEventStream<Value>
    ) async throws -> RuntimeTypedEvent<Value> {
        try await withThrowingTaskGroup(of: RuntimeTypedEvent<Value>?.self) { group in
            group.addTask {
                var iterator = events.makeAsyncIterator()
                return await iterator.next()
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw ExampleError.receiveTimeout
            }
            defer { group.cancelAll() }
            guard let event = try await group.next() ?? nil else {
                throw ExampleError.unexpectedEvent
            }
            return event
        }
    }
}
