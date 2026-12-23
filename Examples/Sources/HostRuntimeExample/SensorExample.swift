// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyMQTT
import AxolotyWire
import Foundation

/// Two providers and a reader in a fresh coaty/3 namespace.
enum SensorExample {
    enum Failure: Error {
        case timeout
        case unexpectedValue
        case underlying(any Error)
    }

    // MARK: - Values

    // The property names are the wire names. A Coaty object needs these four.
    struct Thermometer: Codable, Sendable, Equatable {
        let objectId: UUID16
        let name: String
        var coreType = "CoatyObject"
        var objectType = SensorExample.sensorType
    }

    struct Offset: Codable, Sendable {
        let offset: Int
    }

    struct Reading: Codable, Sendable, Equatable {
        let celsius: Int
    }

    static let sensorType = "com.example.Thermometer"

    // MARK: - Workflow

    static func run(port: UInt16 = 1883) async throws(Failure) {
        do {
            let broker = try MQTTBindingConfiguration(host: "127.0.0.1", port: port)
            try await exchange(namespace: "sensors-\(UUID().uuidString.lowercased())") {
                try MQTTBinding(configuration: broker)
            }
        } catch {
            throw error as? Failure ?? .underlying(error)
        }
    }

    private static func exchange(
        namespace: String, transport: () throws -> any AxolotyRuntimeTransport
    ) async throws {
        // The JSON codec works for coaty/3, which is what MQTT carries.
        let thermometers = try RuntimeObjectContract<Thermometer>(objectType: sensorType, object: .json())
        let read = try RuntimeCallContract<Offset, Reading>(
            operation: "thermometer.read", parameters: .json(), output: .json()
        )
        let readerID = UUID16(UUID())
        let reader = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: readerID, namespace: namespace).finish(),
            transport: try transport()
        )

        func provider(_ sensor: Thermometer, celsius: Int, sourceID: UUID16) throws -> AxolotyRuntime {
            var builder = try RuntimeBuilder(sourceID: sourceID, namespace: namespace)
            // Typed responders exist for Call only. This one answers any Discover from the
            // reader. A real provider also matches the requested types.
            try builder.respond(to: .discover) { invocation in
                guard case let .deliver(delivery) = invocation.action,
                      delivery.routingKey.sourceID == readerID else { return .noResponse }
                return .response(try resolve(sensor))
            }
            try builder.respond(to: read) { call in
                call.sourceID == readerID
                    ? .response(Reading(celsius: celsius + call.parameters.offset)) : .noResponse
            }
            return AxolotyRuntime(definition: try builder.finish(), transport: try transport())
        }

        let insideID = UUID16(UUID())
        let outsideID = UUID16(UUID())
        let inside = Thermometer(objectId: UUID16(UUID()), name: "inside")
        let outside = Thermometer(objectId: UUID16(UUID()), name: "outside")
        let insideProvider = try provider(inside, celsius: 21, sourceID: insideID)
        let outsideProvider = try provider(outside, celsius: 8, sourceID: outsideID)
        let expected = [insideID: inside, outsideID: outside]

        try await reader.withRunning { reader in
            try await reader.observe(thermometers, overflow: .lossSensitive(capacity: 8)) { advertisements in
                try await insideProvider.withRunning { insideProvider in
                    try await outsideProvider.withRunning { outsideProvider in
                        try await insideProvider.publish(thermometers.advertisement(inside))
                        try await outsideProvider.publish(thermometers.advertisement(outside))
                        guard try await bySource(advertisements, count: 2) == expected else {
                            throw Failure.unexpectedValue
                        }

                        let resolved = try await reader.collect(
                            thermometers.discovery(), limit: 2, by: { $0.context.sourceID },
                            deadline: .now + .seconds(5)
                        )
                        var found: [UUID16: Thermometer] = [:]
                        for reply in resolved.replies { found[reply.context.sourceID] = try reply.get() }
                        guard found == expected else { throw Failure.unexpectedValue }
                        print("Verified Advertise and Resolve for two distinct thermometers.")

                        // Both providers answer. Accept the inside sensor's Return.
                        let reading = try await reader.first(
                            read.request(Offset(offset: 1)), accepting: { $0.context.sourceID == insideID },
                            deadline: .now + .seconds(5)
                        ).value
                        guard reading == Reading(celsius: 22) else { throw Failure.unexpectedValue }
                        print("Selected the inside reading of 22 °C.")

                        // No provider handles this operation. Cancel it while it waits.
                        let unhandled = try RuntimeCallContract<Offset, Reading>(
                            operation: "thermometer.unhandled", parameters: .json(), output: .json()
                        )
                        let pending = Task {
                            try await reader.first(unhandled.request(Offset(offset: 1)), deadline: .now + .seconds(5))
                        }
                        try await Task.sleep(for: .milliseconds(200))
                        pending.cancel()
                        do {
                            _ = try await pending.value
                            throw Failure.unexpectedValue
                        } catch RuntimeRequestError.cancelled {
                            guard await reader.diagnosticsSnapshot().pendingRequests == 0 else {
                                throw Failure.unexpectedValue
                            }
                        }
                        print("Cancelled the unanswered Call. No requests remain pending.")

                        try await reader.observeDepartures(overflow: .lossSensitive(capacity: 8)) { departures in
                            try await insideProvider.publish(thermometers.deadvertisement(objectID: inside.objectId))
                            try await outsideProvider.publish(thermometers.deadvertisement(objectID: outside.objectId))
                            let withdrawn = try await bySource(departures, count: 2).mapValues(\.objectIDs)
                            guard withdrawn == [insideID: [inside.objectId], outsideID: [outside.objectId]] else {
                                throw Failure.unexpectedValue
                            }
                        }
                        print("Verified that both thermometers were withdrawn.")
                    }
                }
            }
        }
    }

    /// A Resolve carries the object in its `object` member.
    private static func resolve(_ sensor: Thermometer) throws -> [UInt8] {
        Array(try JSONEncoder().encode(["object": sensor]))
    }

    /// Reads one value from each of `count` sources, within five seconds.
    static func bySource<Value: Sendable>(
        _ events: RuntimeTypedEventStream<Value>, count: Int
    ) async throws -> [UUID16: Value] {
        try await withThrowingTaskGroup(of: [UUID16: Value].self) { group in
            group.addTask {
                var values: [UUID16: Value] = [:]
                for await event in events {
                    values[event.context.sourceID] = try event.get()
                    if values.count == count { return values }
                }
                throw Failure.timeout
            }
            group.addTask {
                try await Task.sleep(for: .seconds(5))
                throw Failure.timeout
            }
            defer { group.cancelAll() }
            guard let values = try await group.next() else { throw Failure.timeout }
            return values
        }
    }
}
