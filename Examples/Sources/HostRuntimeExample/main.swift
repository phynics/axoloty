// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyMQTT
import AxolotyWire
import Foundation

@main
struct HostRuntimeExample {
    private enum ExampleError: Error {
        case rejected(RuntimeReceipt)
        case receiveTimeout
        case unexpectedEvent
    }

    private struct ChannelPayload: Codable, Equatable {
        struct Count: Codable, Equatable {
            let count: Int
        }

        let privateData: Count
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
        let senderID = UUID16(bytes: UUID().uuid)
        let receiverID = UUID16(bytes: UUID().uuid)
        let channel = "example-count"
        let broker = try MQTTBindingConfiguration(host: "127.0.0.1")
        let senderBuilder = try RuntimeBuilder(
            identity: RuntimeIdentity(id: senderID, name: "example-sender"),
            namespace: namespace
        )
        var receiverBuilder = try RuntimeBuilder(
            identity: RuntimeIdentity(id: receiverID, name: "example-receiver"),
            namespace: namespace
        )
        let events = try receiverBuilder.events(matching: .channel(identifier: channel), buffering: .fail(capacity: 4))
        let sender = AxolotyRuntime(definition: try senderBuilder.finish(), transport: try MQTTBinding(configuration: broker))
        let receiver = AxolotyRuntime(definition: try receiverBuilder.finish(), transport: try MQTTBinding(configuration: broker))
        do {
            try await receiver.start()
            try await sender.start()
            let value = ChannelPayload(privateData: .init(count: 42))
            let payload = Array(try JSONEncoder().encode(value))
            let receipt = await sender.publish(.channel(identifier: channel, payload: payload))
            guard receipt == .accepted else { throw ExampleError.rejected(receipt) }
            let received = try await nextEvent(from: events)
            guard received.context.provenance == .transport,
                  received.context.sourceID == senderID,
                  received.value == payload,
                  try JSONDecoder().decode(ChannelPayload.self, from: Data(received.value)) == value else {
                throw ExampleError.unexpectedEvent
            }
            print("Receiver verified the sender and Channel payload over MQTT.")
        } catch {
            await sender.close()
            await receiver.close()
            throw error
        }
        await sender.close()
        await receiver.close()
    }

    private static func nextEvent(from events: RuntimeEventStream) async throws -> RuntimeEventValue {
        try await withThrowingTaskGroup(of: RuntimeEventValue?.self) { group in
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
