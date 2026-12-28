// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
@_spi(AxolotyExperimental) import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire
import Synchronization
import Testing

private let requesterID = "00000000-0000-4000-8000-00000000000a"
private let responderID = "00000000-0000-4000-8000-00000000000b"
private let sensorID = "00000000-0000-4000-8000-0000000000c1"
private let lampID = "00000000-0000-4000-8000-0000000000c2"
private let sensorType = "com.example.Sensor"
private let lampType = "com.example.Lamp"
private let responderProfiles: [WireProfile] = [.coaty3JSON, .axoloty1CBOR]

private struct CodecFailure: Error {}

/// An object of any type, so that a test can also answer with the wrong one.
private struct Thing: Sendable, Equatable {
    let id: UUID16
    var type = sensorType
}

private func uuid(_ value: String) throws -> UUID16 {
    try #require(UUID16(parsing: value))
}

private func writeString(_ writer: inout WireWriter, _ key: StaticString, _ value: String) throws {
    var copy = value
    try copy.withUTF8 { bytes in
        try writer.writeStringField(key, ByteSlice(bytes: bytes.baseAddress!, length: bytes.count))
    }
}

private func contract(_ type: String) throws -> RuntimeObjectContract<Thing> {
    try RuntimeObjectContract(objectType: type, object: .object(
        encode: { thing, writer in
            try writer.beginObject()
            try writeString(&writer, "coreType", "CoatyObject")
            try writer.writeComma()
            try writeString(&writer, "name", "probe")
            try writer.writeComma()
            try writer.writeUUIDField("objectId", thing.id)
            try writer.writeComma()
            try writeString(&writer, "objectType", thing.type)
            try writer.endObject()
        },
        decode: { reader, _ in
            guard let id = reader.readUUID("objectId"),
                  let type = reader.readString("objectType") else { throw CodecFailure() }
            return Thing(id: id, type: type.asString())
        }
    ))
}

// MARK: - Request payloads

/// Builds request fixtures, including shapes that no typed request can produce.
indirect enum ResponderValue: Sendable {
    case text(String)
    case null
    case number(UInt8)
    case array([ResponderValue])
    case object([(String, ResponderValue)])

    static func types(_ names: String...) -> ResponderValue { .array(names.map(ResponderValue.text)) }

    func bytes(_ profile: WireProfile) -> [UInt8] {
        profile == .coaty3JSON ? Array(json.utf8) : cbor
    }

    /// Text is written as it is, so a test can put an escape in it.
    private var json: String {
        switch self {
        case .text(let value): "\"\(value)\""
        case .null: "null"
        case .number(let value): "\(value)"
        case .array(let items): "[\(items.map(\.json).joined(separator: ","))]"
        case .object(let fields): "{\(fields.map { "\"\($0.0)\":\($0.1.json)" }.joined(separator: ","))}"
        }
    }

    private var cbor: [UInt8] {
        switch self {
        case .text(let value): Self.head(3, value.utf8.count) + Array(value.utf8)
        case .null: [0xF6]
        case .number(let value): Self.head(0, Int(value))
        case .array(let items): items.reduce(Self.head(4, items.count)) { $0 + $1.cbor }
        case .object(let fields):
            fields.reduce(Self.head(5, fields.count)) { $0 + ResponderValue.text($1.0).cbor + $1.1.cbor }
        }
    }

    private static func head(_ major: UInt8, _ value: Int) -> [UInt8] {
        switch value {
        case ..<24: [major << 5 | UInt8(value)]
        case ..<256: [major << 5 | 24, UInt8(value)]
        default: [major << 5 | 25, UInt8(value >> 8), UInt8(value & 0xFF)]
        }
    }
}

// MARK: - Fixtures

private struct ObjectNode: Sendable {
    let profile: WireProfile
    let transport: TestTransport
    let runtime: AxolotyRuntime

    init(
        _ source: String, profile: WireProfile, capacities: RuntimeCapacities? = nil,
        configure: (inout RuntimeBuilder) throws -> Void = { _ in }
    ) async throws {
        var builder = try RuntimeBuilder(sourceID: try uuid(source), namespace: "test", capacities: capacities)
        try configure(&builder)
        self.profile = profile
        transport = TestTransport(wireProfile: profile)
        runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
    }

    func published(_ event: String) async -> [RuntimeOutboundMessage] {
        await transport.publications().filter { routeEventType($0.route) == event }
    }

    func published(_ event: String, number: Int) async throws -> RuntimeOutboundMessage {
        try await waitUntil("\(number) published \(event)") { await published(event).count >= number }
        return await published(event)[number - 1]
    }

    func receive(_ message: RuntimeOutboundMessage) async {
        #expect(await runtime.receive(.profile(
            route: message.route, payload: message.payload, nowMS: monotonicNowMS()
        )) == .accepted)
    }

    /// Delivers the `number`th request that no typed request can produce.
    func receive(_ event: String, _ payload: ResponderValue, number: Int) async {
        let prefix = profile == .coaty3JSON ? "coaty/3" : "axoloty/1"
        #expect(await runtime.receive(.profile(
            route: "\(prefix)/test/\(event)/\(requesterID)/00000000-0000-4000-8000-0000000001\(10 + number)",
            payload: payload.bytes(profile), nowMS: monotonicNowMS()
        )) == .accepted, "\(payload)")
    }
}

/// A requester and a responder joined by hand.
private struct ObjectPair: Sendable {
    let requester: ObjectNode
    let responder: ObjectNode

    init(
        profile: WireProfile, capacities: RuntimeCapacities? = nil,
        configure: (inout RuntimeBuilder) throws -> Void
    ) async throws {
        requester = try await ObjectNode(requesterID, profile: profile, capacities: capacities)
        responder = try await ObjectNode(responderID, profile: profile, capacities: capacities, configure: configure)
    }

    /// Sends a typed request and returns the first reply.
    func answer<Reply: Sendable>(
        to request: RuntimeScopedRequest<Reply>
    ) async throws -> Result<Reply, RuntimeTypedEventFailure> {
        let (event, response) = request.capability == .discover ? ("DSC", "RSV") : ("QRY", "RTV")
        let requests = await requester.published(event).count
        let replies = await responder.published(response).count
        let runtime = requester.runtime
        let deadline = ContinuousClock.now.advanced(by: .seconds(20))
        let collected = Task { try await runtime.collect(request, limit: 1, deadline: deadline) }
        await responder.receive(try await requester.published(event, number: requests + 1))
        let reply = try await responder.published(response, number: replies + 1)
        // A reply belongs to its request only with the same correlation.
        let sent = try await requester.published(event, number: requests + 1)
        #expect(reply.route.split(separator: "/").last == sent.route.split(separator: "/").last)
        await requester.receive(reply)
        let first = try await collected.value.replies.first
        return try #require(first).result
    }

    func close() async {
        await requester.runtime.close()
        await responder.runtime.close()
    }
}

extension AxolotyRuntimeTests {
    // MARK: - Matching

    @Test("two typed responders each answer only their own object type", arguments: responderProfiles)
    func objectRespondersByType(profile: WireProfile) async throws {
        let sensors = try contract(sensorType)
        let lamps = try contract(lampType)
        let sensor = Thing(id: try uuid(sensorID))
        let lamp = Thing(id: try uuid(lampID), type: lampType)
        let pair = try await ObjectPair(profile: profile) { builder in
            try builder.respondToDiscovery(of: sensors) { _ in sensor }
            try builder.respondToDiscovery(of: lamps) { _ in lamp }
            try builder.respondToQuery(of: sensors) { _ in [sensor, sensor] }
            try builder.respondToQuery(of: lamps) { _ in [] }
        }
        #expect(try await pair.answer(to: lamps.discovery()) == .success(lamp))
        #expect(try await pair.answer(to: sensors.discovery()) == .success(sensor))
        #expect(try await pair.answer(to: sensors.query()) == .success([sensor, sensor]))
        #expect(try await pair.answer(to: lamps.query()) == .success([]))
        await pair.close()
    }

    @Test("a Discover by identifier reaches the handler with it, and nil sends nothing", arguments: responderProfiles)
    func discoveryResponderByIdentifier(profile: WireProfile) async throws {
        let sensors = try contract(sensorType)
        let sensor = Thing(id: try uuid(sensorID))
        let seen = Mutex<[RuntimeDiscoveryInvocation]>([])
        let pair = try await ObjectPair(profile: profile) { builder in
            try builder.respondToDiscovery(of: sensors) { request in
                seen.withLock { $0.append(request) }
                return request.objectID == sensor.id ? sensor : nil
            }
            try builder.respondToQuery(of: sensors) { _ in nil }
        }
        #expect(try await pair.answer(to: sensors.discovery(objectID: sensor.id)) == .success(sensor))
        // SensorThings peers send the type with the identifier.
        await pair.responder.receive("DSC", .object([
            ("objectId", .text(sensorID)), ("objectTypes", .types(lampType, sensorType)),
        ]), number: 1)
        _ = try await pair.responder.published("RSV", number: 2)

        await pair.responder.receive("DSC", .object([("objectId", .text(lampID))]), number: 2)
        await pair.responder.receive("DSC", .object([("objectTypes", .types(sensorType))]), number: 3)
        await pair.responder.receive("QRY", .object([("objectTypes", .types(sensorType))]), number: 4)
        try await waitUntil("handlers started") { seen.withLock { $0.count } == 4 }
        // Stopping drains the handlers, so each result was processed.
        await pair.responder.runtime.stop()
        #expect(await pair.responder.published("RSV").count == 2)
        #expect(await pair.responder.published("RTV").isEmpty)
        // Handlers run on their own tasks, so the last two can start in any order.
        let requests = seen.withLock { $0 }
        #expect(requests.prefix(2).map(\.objectID) == [sensor.id, sensor.id])
        let others: Set<UUID16?> = [try uuid(lampID), nil]
        #expect(Set(requests.suffix(2).map(\.objectID)) == others)
        let source = try uuid(requesterID)
        #expect(requests.allSatisfy { $0.sourceID == source })
        #expect(Set(requests.map(\.correlationID)).count == 4)
        await pair.close()
    }

    @Test("requests with other selectors go to a raw handler registered later", arguments: responderProfiles)
    func objectRespondersLeaveOtherRequestsRaw(profile: WireProfile) async throws {
        let sensors = try contract(sensorType)
        let types = ResponderValue.types(sensorType)
        let sensor = Thing(id: try uuid(sensorID))
        let raw = Mutex<[UUID16?]>([])
        let typed = Mutex(0)
        let responder = try await ObjectNode(responderID, profile: profile) { builder in
            try builder.respondToDiscovery(of: sensors) { _ in
                typed.withLock { $0 += 1 }
                return sensor
            }
            try builder.respondToQuery(of: sensors) { _ in
                typed.withLock { $0 += 1 }
                return [sensor]
            }
            for selector in [RuntimeResponderSelector.discover, .query] {
                try builder.respond(to: selector, maximumConcurrentInvocations: 16) { invocation in
                    raw.withLock { $0.append(invocation.request?.correlationID) }
                    return .noResponse
                }
            }
        }
        let requests: [(String, ResponderValue)] = [
            ("DSC", .object([])),
            ("DSC", .object([("externalId", .text("x"))])),
            ("DSC", .object([("externalId", .text("x")), ("objectTypes", types)])),
            ("DSC", .object([("coreTypes", .types("CoatyObject"))])),
            ("DSC", .object([("coreTypes", .types("CoatyObject")), ("objectTypes", types)])),
            ("DSC", .object([("objectId", .text("not-a-uuid"))])),
            ("DSC", .object([("objectTypes", .types(lampType))])),
            ("DSC", .object([("objectTypes", .array([.text(sensorType), .number(1)]))])),
            ("QRY", .object([])),
            ("QRY", .object([("coreTypes", .types("CoatyObject"))])),
            ("QRY", .object([("objectTypes", types), ("objectFilter", .object([]))])),
            ("QRY", .object([("objectTypes", types), ("objectJoinConditions", .array([]))])),
        ]
        for (number, request) in requests.enumerated() {
            await responder.receive(request.0, request.1, number: number)
        }
        try await waitUntil("raw handlers ran") { raw.withLock { $0.count } == requests.count }
        #expect(typed.withLock { $0 } == 0)
        await responder.receive("DSC", .object([("objectTypes", types)]), number: 20)
        await responder.receive("QRY", .object([("objectTypes", types)]), number: 21)
        _ = try await responder.published("RSV", number: 1)
        _ = try await responder.published("RTV", number: 1)
        #expect(raw.withLock { $0.count } == requests.count)
        await responder.runtime.close()
    }

    @Test("a request that no responder matches is not answered", arguments: responderProfiles)
    func objectResponderWithoutMatch(profile: WireProfile) async throws {
        let sensors = try contract(sensorType)
        let sensor = Thing(id: try uuid(sensorID))
        let responder = try await ObjectNode(responderID, profile: profile) { builder in
            try builder.respondToDiscovery(of: sensors) { _ in sensor }
            try builder.respondToQuery(of: sensors) { _ in [sensor] }
        }
        await responder.receive("DSC", .object([("objectTypes", .types(lampType))]), number: 1)
        await responder.receive("QRY", .object([
            ("objectTypes", .types(sensorType)), ("objectFilter", .object([])),
        ]), number: 2)
        // Stopping drains the handlers, so none of them can still answer.
        await responder.runtime.stop()
        #expect(await responder.transport.sentCount() == 0)
        await responder.runtime.close()
    }

    @Test("the first registration that matches answers", arguments: [true, false])
    func objectResponderOrder(rawFirst: Bool) async throws {
        let sensors = try contract(sensorType)
        let sensor = Thing(id: try uuid(sensorID))
        let lamp = Thing(id: try uuid(lampID))
        let raw = Array(#"{"object":{"coreType":"CoatyObject","name":"n","objectId":"\#(lampID)","objectType":"\#(sensorType)"}}"#.utf8)
        let pair = try await ObjectPair(profile: .coaty3JSON) { builder in
            if rawFirst { try builder.respond(to: .discover) { _ in .response(raw) } }
            try builder.respondToDiscovery(of: sensors) { _ in sensor }
            try builder.respondToDiscovery(of: sensors) { _ in throw CodecFailure() }
            if !rawFirst { try builder.respond(to: .discover) { _ in .response(raw) } }
        }
        #expect(try await pair.answer(to: sensors.discovery()) == .success(rawFirst ? lamp : sensor))
        await pair.close()
    }

    @Test("a Discover by identifier asks the typed responders in turn", arguments: responderProfiles)
    func discoveryByIdentifierAsksInTurn(profile: WireProfile) async throws {
        let sensors = try contract(sensorType)
        let lamps = try contract(lampType)
        let lamp = Thing(id: try uuid(lampID), type: lampType)
        let asked = Mutex<[String]>([])
        let pair = try await ObjectPair(profile: profile) { builder in
            try builder.respondToDiscovery(of: sensors) { _ in
                asked.withLock { $0.append("sensors") }
                return nil
            }
            // A Query responder in between does not end the sequence.
            try builder.respondToQuery(of: sensors) { _ in nil }
            try builder.respondToDiscovery(of: lamps, maximumConcurrentInvocations: 1) { request in
                asked.withLock { $0.append("lamps") }
                return request.objectID == lamp.id ? lamp : nil
            }
            try builder.respond(to: .discover) { _ in
                asked.withLock { $0.append("raw") }
                return .noResponse
            }
            try builder.respondToDiscovery(of: lamps) { _ in
                asked.withLock { $0.append("after raw") }
                return lamp
            }
        }
        let runtime = pair.responder.runtime
        #expect(try await pair.answer(to: lamps.discovery(objectID: lamp.id)) == .success(lamp))
        #expect(asked.withLock { $0 } == ["sensors", "lamps"])

        // Nobody has this object, so no reply is sent.
        await pair.responder.receive("DSC", .object([("objectId", .text(sensorID))]), number: 1)
        try await waitUntil("sequence ended") { await runtime.executor.activeHandlers == 0 }
        #expect(asked.withLock { $0 } == ["sensors", "lamps", "sensors", "lamps"])

        // A request that names the type is only for its own responder.
        await pair.responder.receive("DSC", .object([
            ("objectId", .text(lampID)), ("objectTypes", .types(sensorType)),
        ]), number: 2)
        try await waitUntil("handler ended") { await runtime.executor.activeHandlers == 0 }
        #expect(asked.withLock { $0 } == ["sensors", "lamps", "sensors", "lamps", "sensors"])
        // Stopping sends every accepted reply first.
        await runtime.stop()
        #expect(await pair.responder.published("RSV").count == 1)
        await pair.close()
    }

    @Test("a responder that throws or returns the wrong object ends the sequence", arguments: [true, false])
    func discoveryByIdentifierEndsWithAnError(isThrowing: Bool) async throws {
        let sensors = try contract(sensorType)
        let sensor = Thing(id: try uuid(sensorID))
        let lamps = try contract(lampType)
        let isNextAsked = Mutex(false)
        let responder = try await ObjectNode(responderID, profile: .coaty3JSON) { builder in
            try builder.respondToDiscovery(of: sensors) { _ in
                if isThrowing { throw CodecFailure() }
                return sensor
            }
            try builder.respondToDiscovery(of: lamps) { _ in
                isNextAsked.withLock { $0 = true }
                return nil
            }
        }
        let runtime = responder.runtime
        var diagnostics = await runtime.diagnostics().makeAsyncIterator()
        await responder.receive("DSC", .object([("objectId", .text(lampID))]), number: 1)
        #expect(try await nextValue(&diagnostics).kind == .handlerFailed)
        try await waitUntil("handler ended") { await runtime.executor.activeHandlers == 0 }
        await runtime.stop()
        #expect(isNextAsked.withLock { $0 } == false)
        let replies = await responder.published("RSV")
        #expect(replies.count == (isThrowing ? 1 : 0))
        #expect(replies.allSatisfy { String(decoding: $0.payload, as: UTF8.self).contains("-32603") })
        await runtime.close()
    }

    @Test("the next responder obeys its own limit")
    func discoveryByIdentifierObeysLimit() async throws {
        let sensors = try contract(sensorType)
        let lamps = try contract(lampType)
        let started = Mutex(0)
        let responder = try await ObjectNode(responderID, profile: .coaty3JSON) { builder in
            try builder.respondToDiscovery(of: sensors) { _ in nil }
            try builder.respondToDiscovery(of: lamps, maximumConcurrentInvocations: 1) { _ in
                started.withLock { $0 += 1 }
                try await Task.sleep(for: .seconds(60))
                return nil
            }
        }
        let runtime = responder.runtime
        await responder.receive("DSC", .object([("objectTypes", .types(lampType))]), number: 1)
        try await waitUntil("lamps are busy") { started.withLock { $0 } == 1 }
        await responder.receive("DSC", .object([("objectId", .text(lampID))]), number: 2)
        try await waitUntil("lamps refused") { await runtime.diagnosticsSnapshot().handlerSaturation == 1 }
        #expect(await runtime.executor.activeHandlers == 1)
        await runtime.stop()
        #expect(started.withLock { $0 } == 1)
        await runtime.close()
    }

    @Test("a stopping runtime does not ask the next responder")
    func discoveryByIdentifierEndsWhenStopping() async throws {
        let sensors = try contract(sensorType)
        let lamps = try contract(lampType)
        let handler = AsyncStream<Void>.makeStream()
        let module = AsyncStream<Void>.makeStream()
        let isAsked = Mutex(false)
        let isNextAsked = Mutex(false)
        let isStopping = Mutex(false)
        let responder = try await ObjectNode(responderID, profile: .coaty3JSON) { builder in
            try builder.respondToDiscovery(of: sensors) { _ in
                isAsked.withLock { $0 = true }
                for await _ in handler.stream {}
                return nil
            }
            try builder.respondToDiscovery(of: lamps) { _ in
                isNextAsked.withLock { $0 = true }
                return nil
            }
            // Handlers are cancelled only after the modules have stopped.
            try builder.withRuntimeModule(key: "probe", registration: RuntimeModuleRegistration(
                run: { _ in },
                stop: { _ in
                    isStopping.withLock { $0 = true }
                    for await _ in module.stream {}
                }
            ))
        }
        let runtime = responder.runtime
        await responder.receive("DSC", .object([("objectId", .text(lampID))]), number: 1)
        try await waitUntil("sensors are asked") { isAsked.withLock { $0 } }
        let stop = Task { await runtime.stop() }
        try await waitUntil("module stops") { isStopping.withLock { $0 } }
        handler.continuation.finish()
        try await waitUntil("handler ended") { await runtime.executor.activeHandlers == 0 }
        module.continuation.finish()
        await stop.value
        #expect(isNextAsked.withLock { $0 } == false)
        await runtime.close()
    }

    @Test("a busy typed responder has no fallback")
    func objectResponderSaturation() async throws {
        let sensors = try contract(sensorType)
        let started = Mutex(0)
        let raw = Mutex(0)
        let responder = try await ObjectNode(responderID, profile: .coaty3JSON) { builder in
            try builder.respondToQuery(of: sensors, maximumConcurrentInvocations: 1) { _ in
                started.withLock { $0 += 1 }
                try await Task.sleep(for: .seconds(60))
                return nil
            }
            try builder.respond(to: .query) { _ in
                raw.withLock { $0 += 1 }
                return .noResponse
            }
        }
        for number in 1...2 {
            await responder.receive("QRY", .object([("objectTypes", .types(sensorType))]), number: number)
        }
        // Each request was dispatched or refused before `receive` returned.
        #expect(await responder.runtime.diagnosticsSnapshot().handlerSaturation == 1)
        try await waitUntil("handler started") { started.withLock { $0 } == 1 }
        await responder.runtime.stop()
        #expect(raw.withLock { $0 } == 0)
        await responder.runtime.close()
    }

    @Test("a JSON escape in a requested type is decoded before it is compared")
    func objectResponderEscapedType() async throws {
        let sensors = try contract(sensorType)
        let sensor = Thing(id: try uuid(sensorID))
        let responder = try await ObjectNode(responderID, profile: .coaty3JSON) { builder in
            try builder.respondToDiscovery(of: sensors) { _ in sensor }
        }
        await responder.receive("DSC", .object([("objectTypes", .types(#"\u0063om.example.Sensor"#))]), number: 1)
        _ = try await responder.published("RSV", number: 1)
        await responder.runtime.close()
    }

    // MARK: - Limits

    @Test("a hosted responder sends a Retrieve above the common limits", arguments: responderProfiles)
    func queryResponderHosted(profile: WireProfile) async throws {
        let sensors = try contract(sensorType)
        // More than 24 objects and more than 2,048 bytes.
        let objects = Array(repeating: Thing(id: try uuid(sensorID)), count: 40)
        let pair = try await ObjectPair(profile: profile, capacities: try runtimeRetentionTrial(limit: 16_384)) { builder in
            try builder.respondToQuery(of: sensors) { _ in objects }
        }
        #expect(try await pair.answer(to: sensors.query()) == .success(objects))
        await pair.close()
    }

    @Test("at most 512 requested types are matched", arguments: responderProfiles)
    func objectResponderTypeLimit(profile: WireProfile) async throws {
        let sensors = try contract(sensorType)
        let sensor = Thing(id: try uuid(sensorID))
        let responder = try await ObjectNode(
            responderID, profile: profile, capacities: try runtimeRetentionTrial(limit: 16_384)
        ) { builder in
            try builder.respondToDiscovery(of: sensors) { _ in sensor }
        }
        for (number, others) in [512, 511].enumerated() {
            let names = Array(repeating: ResponderValue.text("x"), count: others) + [.text(sensorType)]
            await responder.receive("DSC", .object([("objectTypes", .array(names))]), number: number)
        }
        let resolved = try await responder.published("RSV", number: 1)
        #expect(resolved.route.hasSuffix("11"))
        await responder.runtime.stop()
        #expect(await responder.published("RSV").count == 1)
        await responder.runtime.close()
    }

    @Test("An early CBOR hit with 513 names falls through to raw within the default frame")
    func discoverMatchingRawFallback() async throws {
        let type = DiscoverProbe.name
        let sensors = try contract(type)
        let sensor = Thing(id: try uuid(sensorID), type: type)
        let raw = Mutex<[UUID16?]>([])
        let responder = try await ObjectNode(responderID, profile: .axoloty1CBOR) { builder in
            try builder.respondToDiscovery(of: sensors) { _ in sensor }
            try builder.respond(to: .discover) { invocation in
                raw.withLock { $0.append(invocation.request?.correlationID) }
                return .noResponse
            }
        }
        defer { await responder.runtime.close() }
        for (number, count) in [512, 513].enumerated() {
            let names = [ResponderValue.text(type)] + Array(repeating: .text("x"), count: count - 1)
            await responder.receive("DSC", .object([("objectTypes", .array(names))]), number: number)
        }
        let reply = try await responder.published("RSV", number: 1)
        #expect(reply.route.hasSuffix("10"))
        try await waitUntil("raw handler ran") { raw.withLock { !$0.isEmpty } }
        await responder.runtime.stop()
        #expect(await responder.published("RSV").count == 1)
        #expect(raw.withLock { $0 } == [UUID16(parsing: "00000000-0000-4000-8000-000000000111")])
    }

    @Test("Discover answers use exact membership before and after Advertise", arguments: responderProfiles)
    func discoverMatchingHost(profile: WireProfile) async throws {
        let type = DiscoverProbe.name
        let sensors = try contract(type)
        let sensor = Thing(id: try uuid(sensorID), type: type)
        let responder = try await ObjectNode(responderID, profile: profile) { builder in
            try builder.respondToDiscovery(of: sensors) { _ in sensor }
        }
        defer { await responder.runtime.close() }
        var expected = 0
        var number = 0
        for advertised in [false, true] {
            if advertised { try await responder.runtime.publish(sensors.advertisement(sensor)) }
            for probe in DiscoverProbe.common(profile) {
                await responder.receive("DSC", probe.value, number: number)
                if probe.decision == .match {
                    expected += 1
                    let reply = try await responder.published("RSV", number: expected)
                    #expect(reply.route.hasSuffix("/RSV/\(responderID)/00000000-0000-4000-8000-0000000001\(10 + number)"))
                }
                number += 1
            }
        }
        await responder.runtime.stop()
        #expect(await responder.published("RSV").count == expected)
    }

    // MARK: - Failures

    @Test("a throwing object handler sends a generic error and keeps the detail local", arguments: responderProfiles)
    func objectResponderThrows(profile: WireProfile) async throws {
        let sensors = try contract(sensorType)
        let pair = try await ObjectPair(profile: profile) { builder in
            try builder.respondToDiscovery(of: sensors) { _ in throw CodecFailure() }
            try builder.respondToQuery(of: sensors) { _ in throw CodecFailure() }
        }
        var diagnostics = await pair.responder.runtime.diagnostics().makeAsyncIterator()
        let expected = RuntimeTypedEventFailure.remote(code: -32603, message: "Internal error")
        #expect(try await pair.answer(to: sensors.discovery()) == .failure(expected))
        #expect(try await pair.answer(to: sensors.query()) == .failure(expected))
        for _ in 1...2 {
            let diagnostic = try await nextValue(&diagnostics)
            #expect(diagnostic.kind == .handlerFailed)
            #expect(diagnostic.detail.contains("CodecFailure"))
        }
        await pair.close()
    }

    @Test("an object that does not answer the request is not sent", arguments: responderProfiles)
    func objectResponderWrongObject(profile: WireProfile) async throws {
        let sensors = try contract(sensorType)
        let sensor = Thing(id: try uuid(sensorID))
        let lamp = Thing(id: try uuid(lampID), type: lampType)
        let responder = try await ObjectNode(responderID, profile: profile) { builder in
            try builder.respondToDiscovery(of: sensors) { $0.objectID == nil ? lamp : sensor }
            try builder.respondToQuery(of: sensors) { _ in [sensor, lamp] }
        }
        var diagnostics = await responder.runtime.diagnostics().makeAsyncIterator()
        let requests: [(String, ResponderValue, String)] = [
            ("DSC", .object([("objectTypes", .types(sensorType))]), "objectType"),
            ("DSC", .object([("objectId", .text(lampID))]), "objectId"),
            ("QRY", .object([("objectTypes", .types(sensorType))]), "objectType"),
        ]
        for (number, request) in requests.enumerated() {
            await responder.receive(request.0, request.1, number: number)
            let diagnostic = try await nextValue(&diagnostics)
            #expect(diagnostic.kind == .handlerFailed)
            #expect(diagnostic.detail.contains(request.2))
        }
        #expect(await responder.transport.sentCount() == 0)
        await responder.runtime.close()
    }

    @Test("an object responder obeys the registration limits")
    func objectResponderRegistration() throws {
        let sensors = try contract(sensorType)
        var builder = try RuntimeBuilder(
            sourceID: .zero, namespace: "test", capacities: try RuntimeCapacities(handlers: 2, handlersInFlight: 2)
        )
        #expect(throws: AxolotyError.self) {
            try builder.respondToDiscovery(of: sensors, maximumConcurrentInvocations: 0) { _ in nil }
        }
        // The default of 4 is capped by `handlersInFlight`.
        let discovery = try builder.respondToDiscovery(of: sensors) { _ in nil }
        let query = try builder.respondToQuery(of: sensors) { _ in nil }
        #expect([discovery, query] == [0, 1])
        #expect(throws: AxolotyError.self) {
            try builder.respondToQuery(of: sensors) { _ in nil }
        }
        let handlers = try builder.finish().registrations.handlers
        #expect(handlers.map(\.maximumConcurrentInvocations) == [2, 2])
    }
}
