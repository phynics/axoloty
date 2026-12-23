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

    struct Thermometer: Sendable, Equatable {
        let id: UUID16
        let name: String
    }

    private static let sensorType = "com.example.Thermometer"

    // MARK: - Contracts

    // A codec writes and reads one value. The runtime adds the event around it.
    static let thermometer = RuntimeValueCodec<Thermometer>.object(
        encode: encodeThermometer,
        decode: { reader, wire in
            guard let id = reader.readUUID("objectId"), let name = reader.readString("name") else {
                throw Failure.unexpectedValue
            }
            var storage = InlineArray<128, UInt8>(repeating: 0)
            let count = try wire.copyDecodedString(name, into: &storage)
            return Thermometer(id: id, name: withUnsafeBytes(of: storage) {
                String(decoding: $0.prefix(count), as: UTF8.self)
            })
        }
    )

    @Sendable private static func encodeThermometer(_ value: Thermometer, to writer: inout WireWriter) throws {
        try writer.beginObject()
        try write("coreType", "CoatyObject", to: &writer)
        try writer.writeComma()
        try write("objectType", sensorType, to: &writer)
        try writer.writeComma()
        try writer.writeUUIDField("objectId", value.id)
        try writer.writeComma()
        try write("name", value.name, to: &writer)
        try writer.endObject()
    }

    static func integer(_ key: StaticString) -> RuntimeValueCodec<Int> {
        .object(
            encode: { value, writer in
                try writer.beginObject()
                try writer.writeIntField(key, value)
                try writer.endObject()
            },
            decode: { reader, _ in
                guard let value = reader.readInt(key) else { throw Failure.unexpectedValue }
                return value
            }
        )
    }

    private static func write(_ key: StaticString, _ value: String, to writer: inout WireWriter) throws {
        var value = value
        try value.withUTF8 {
            try writer.writeStringField(key, ByteSlice(bytes: $0.baseAddress!, length: $0.count))
        }
    }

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
        let thermometers = try RuntimeObjectContract(objectType: sensorType, object: thermometer)
        let read = try RuntimeCallContract(
            operation: "thermometer.read", parameters: integer("offset"), output: integer("celsius")
        )
        let readerID = UUID16(bytes: UUID().uuid)
        let reader = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: readerID, namespace: namespace).finish(),
            transport: try transport()
        )

        func provider(_ sensor: Thermometer, celsius: Int, sourceID: UUID16) throws -> AxolotyRuntime {
            let link = try transport()
            let wire = WireCodec(profile: link.wireProfile)
            var builder = try RuntimeBuilder(sourceID: sourceID, namespace: namespace)
            // Typed responders exist for Call only. This one answers any Discover from the
            // reader. A real provider also matches the requested types.
            try builder.respond(to: .discover) { invocation in
                guard case let .deliver(delivery) = invocation.action,
                      delivery.routingKey.sourceID == readerID else { return .noResponse }
                return .response(try resolve(sensor, wire: wire))
            }
            try builder.respond(to: read) { call in
                call.sourceID == readerID ? .response(celsius + call.parameters) : .noResponse
            }
            return AxolotyRuntime(definition: try builder.finish(), transport: link)
        }

        let insideID = UUID16(bytes: UUID().uuid)
        let outsideID = UUID16(bytes: UUID().uuid)
        let inside = Thermometer(id: UUID16(bytes: UUID().uuid), name: "inside")
        let outside = Thermometer(id: UUID16(bytes: UUID().uuid), name: "outside")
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
                            read.request(1), accepting: { $0.context.sourceID == insideID },
                            deadline: .now + .seconds(5)
                        ).value
                        guard reading == 22 else { throw Failure.unexpectedValue }
                        print("Selected the inside reading of 22 °C.")

                        // No provider handles this operation. Cancel it while it waits.
                        let unhandled = try RuntimeCallContract(
                            operation: "thermometer.unhandled",
                            parameters: integer("offset"), output: integer("celsius")
                        )
                        let pending = Task {
                            try await reader.first(unhandled.request(1), deadline: .now + .seconds(5))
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
                            try await insideProvider.publish(thermometers.deadvertisement(objectID: inside.id))
                            try await outsideProvider.publish(thermometers.deadvertisement(objectID: outside.id))
                            let withdrawn = try await bySource(departures, count: 2).mapValues(\.objectIDs)
                            guard withdrawn == [insideID: [inside.id], outsideID: [outside.id]] else {
                                throw Failure.unexpectedValue
                            }
                        }
                        print("Verified that both thermometers were withdrawn.")
                    }
                }
            }
        }
    }

    /// A Resolve carries the same object the codec writes, in the transport's profile.
    private static func resolve(_ sensor: Thermometer, wire: WireCodec) throws -> [UInt8] {
        var buffer = [UInt8](repeating: 0, count: 512)
        return try buffer.withUnsafeMutableBufferPointer { storage in
            var writer = wire.writer(buffer: storage.baseAddress!, capacity: storage.count)
            try writer.beginObject()
            try writer.writeKey("object")
            try encodeThermometer(sensor, to: &writer)
            try writer.endObject()
            return Array(storage.prefix(writer.position))
        }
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
