// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
import AxolotyMQTT
import AxolotyWire
import Foundation

/// Two providers and a reader in a fresh coaty/3 namespace.
enum SensorExample {
    enum Failure: Error {
        case rejected(RuntimeReceipt)
        case timeout
        case cancelled
        case streamEnded
        case unexpectedValue
        case inactiveRequest
        case underlying(any Error)
    }

    private static let sensorType = "com.example.Thermometer"
    private static let operation = "thermometer.read"

    // Application-owned Coaty JSON envelopes.
    private struct Sensor: Codable, Equatable {
        let coreType: String
        let objectType: String
        let objectId: String
        let name: String
    }
    private struct Advertisement: Codable, Equatable { let object: Sensor }
    private struct Discovery: Codable { let objectTypes: [String] }
    private struct Read: Codable {
        struct Parameters: Codable { let offset: Int8 }
        let parameters: Parameters
    }
    private struct Reading: Codable {
        struct Result: Codable { let celsius: Int }
        let result: Result
    }

    static func run(port: UInt16 = 1883) async throws(Failure) {
        let namespace = "sensors-\(UUID().uuidString.lowercased())"
        let readerID = UUID16(bytes: UUID().uuid)
        let discoveryID = UUID16(bytes: UUID().uuid)
        let callID = UUID16(bytes: UUID().uuid)
        var runtimes: [AxolotyRuntime] = []
        do {
            let broker = try MQTTBindingConfiguration(host: "127.0.0.1", port: port)
            var builder = try RuntimeBuilder(sourceID: readerID, namespace: namespace)
            let advertisements = try builder.events(
                matching: .advertise(objectType: sensorType), buffering: .fail(capacity: 8)
            )
            let resolves = try builder.events(
                matching: .correlatedResponse(capability: .resolve, correlationID: discoveryID),
                buffering: .fail(capacity: 4)
            )
            let returns = try builder.events(
                matching: .correlatedResponse(capability: .returnEvent, correlationID: callID),
                buffering: .fail(capacity: 4)
            )
            let reader = AxolotyRuntime(definition: try builder.finish(), transport: try MQTTBinding(configuration: broker))
            runtimes.append(reader)
            try await reader.start()

            var expected: [UUID16: Advertisement] = [:]
            for (name, celsius) in [("inside", 21), ("outside", 8)] {
                let sourceID = UUID16(bytes: UUID().uuid)
                let advertisement = Advertisement(object: Sensor(
                    coreType: "CoatyObject", objectType: sensorType,
                    objectId: UUID().uuidString.lowercased(), name: name
                ))
                let payload = Array(try JSONEncoder().encode(advertisement))
                var provider = try RuntimeBuilder(sourceID: sourceID, namespace: namespace)
                try provider.respond(to: RuntimeResponderSelector.discover) { invocation in
                    guard case let .deliver(delivery) = invocation.action,
                          delivery.routingKey.sourceID == readerID else { return .noResponse }
                    let discovery = try JSONDecoder().decode(Discovery.self, from: Data(delivery.payload))
                    return discovery.objectTypes.contains(sensorType) ? .response(payload) : .noResponse
                }
                try provider.respond(to: .call(operation: operation)) { invocation in
                    guard case let .deliver(delivery) = invocation.action,
                          delivery.routingKey.sourceID == readerID else { return .noResponse }
                    let read = try JSONDecoder().decode(Read.self, from: Data(delivery.payload))
                    let reply = Reading(result: .init(celsius: celsius + Int(read.parameters.offset)))
                    return .response(Array(try JSONEncoder().encode(reply)))
                }
                let runtime = AxolotyRuntime(definition: try provider.finish(), transport: try MQTTBinding(configuration: broker))
                runtimes.append(runtime)
                try await runtime.start()
                let receipt = await runtime.publish(.advertise(payload))
                guard receipt == .accepted else { throw Failure.rejected(receipt) }
                expected[sourceID] = advertisement
            }

            let sources = Set(expected.keys)
            let announced = try await collect(advertisements, from: sources, correlationID: nil)
            let discovery = Array(try JSONEncoder().encode(Discovery(objectTypes: [sensorType])))
            let resolved = try await responses(reader, id: discoveryID, stream: resolves, from: sources) { id in
                .discover(correlationID: id, payload: discovery, timeoutMS: 10_000)
            }
            let decoder = JSONDecoder()
            let objects = try resolved.mapValues { try decoder.decode(Advertisement.self, from: Data($0)) }
            guard objects == expected,
                  try announced.mapValues({ try decoder.decode(Advertisement.self, from: Data($0)) }) == objects,
                  let inside = objects.first(where: { $0.value.object.name == "inside" })?.key else {
                throw Failure.unexpectedValue
            }
            print("Verified Advertise and Resolve for two distinct thermometers.")

            // Both providers can execute this read. Select only the inside sensor's Return.
            let read = Array(try JSONEncoder().encode(Read(parameters: .init(offset: 1))))
            let replies = try await responses(reader, id: callID, stream: returns, from: [inside]) { id in
                .call(correlationID: id, operation: operation, payload: read, timeoutMS: 10_000)
            }
            guard let bytes = replies[inside],
                  try decoder.decode(Reading.self, from: Data(bytes)).result.celsius == 22 else {
                throw Failure.unexpectedValue
            }
            print("Selected the inside reading of 22 °C and cancelled local response tracking.")

            // No provider handles this operation. Retire the request immediately after admission.
            let outstanding = UUID16(bytes: UUID().uuid)
            let receipt = await reader.request(.call(
                correlationID: outstanding, operation: "thermometer.unhandled", payload: read, timeoutMS: 10_000
            ))
            guard receipt == .accepted else { throw Failure.rejected(receipt) }
            guard await reader.cancel(correlationID: outstanding),
                  !(await reader.cancel(correlationID: outstanding)),
                  await reader.diagnosticsSnapshot().pendingRequests == 0 else { throw Failure.inactiveRequest }
            print("Cancelled the outstanding Call. No requests remain pending.")
        } catch {
            for runtime in runtimes.reversed() { await runtime.close() }
            throw error as? Failure ?? .underlying(error)
        }
        for runtime in runtimes.reversed() { await runtime.close() }
    }

    static func responses(
        _ runtime: AxolotyRuntime, id: UUID16, stream: RuntimeEventStream, from sources: Set<UUID16>,
        timeout: Duration = .seconds(5), request: (UUID16) -> RuntimeRequest
    ) async throws(Failure) -> [UUID16: [UInt8]] {
        let receipt = await runtime.request(request(id))
        guard receipt == .accepted else { throw .rejected(receipt) }
        let values: [UUID16: [UInt8]]
        do {
            values = try await collect(stream, from: sources, correlationID: id, timeout: timeout)
        } catch {
            await runtime.cancel(correlationID: id)
            throw error
        }
        guard await runtime.cancel(correlationID: id) else { throw .inactiveRequest }
        return values
    }

    // Keep one payload per expected source under a single deadline, even on duplicates.
    static func collect(
        _ stream: some AsyncSequence<RuntimeEventValue, Never> & Sendable,
        from sources: Set<UUID16>, correlationID: UUID16?, timeout: Duration = .seconds(5)
    ) async throws(Failure) -> [UUID16: [UInt8]] {
        typealias Outcome = Result<[UUID16: [UInt8]], Failure>
        let outcome = await withTaskGroup(of: Outcome.self) { group in
            group.addTask {
                var values: [UUID16: [UInt8]] = [:]
                for await event in stream {
                    if Task.isCancelled { return .failure(.cancelled) }
                    let context = event.context
                    guard context.provenance == .transport, context.correlationID == correlationID,
                          sources.contains(context.sourceID) else { continue }
                    values[context.sourceID] = event.value
                    if values.count == sources.count { return .success(values) }
                }
                return .failure(.streamEnded)
            }
            group.addTask {
                do { try await Task.sleep(for: timeout) } catch { return .failure(.cancelled) }
                return .failure(.timeout)
            }
            defer { group.cancelAll() }
            return await group.next() ?? .failure(.streamEnded)
        }
        if Task.isCancelled { throw .cancelled }
        return try outcome.get()
    }
}
