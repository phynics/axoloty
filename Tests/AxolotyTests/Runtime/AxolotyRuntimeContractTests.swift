// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire
import Synchronization
import Testing

private let requesterID = "00000000-0000-4000-8000-00000000000a"
private let responderID = "00000000-0000-4000-8000-00000000000b"
private let sensorID = "00000000-0000-4000-8000-0000000000c1"

private func later(_ duration: Duration = .seconds(20)) -> ContinuousClock.Instant {
    ContinuousClock.now.advanced(by: duration)
}

// MARK: - Codecs

private struct CodecFailure: Error {}

/// Keys for the field limit, in deterministic CBOR order.
private let fieldKeys: [StaticString] = [
    "ka", "kb", "kc", "kd", "ke", "kf", "kg", "kh", "ki", "kj", "kk", "kl", "km",
    "kn", "ko", "kp", "kq", "kr", "ks", "kt", "ku", "kv", "kw", "kx", "ky",
]

private struct Reading: Sendable, Equatable {
    var celsius: Int
}

/// An object codec for one integer field.
private func integerCodec<Value: Sendable>(
    _ key: StaticString,
    get: @escaping @Sendable (Value) -> Int,
    make: @escaping @Sendable (Int) -> Value
) -> RuntimeValueCodec<Value> {
    .object(
        encode: { value, writer in
            try writer.beginObject()
            try writer.writeIntField(key, get(value))
            try writer.endObject()
        },
        decode: { reader, _ in
            guard let number = reader.readInt(key) else { throw CodecFailure() }
            return make(number)
        }
    )
}

private let offsetCodec: RuntimeValueCodec<Int> = integerCodec("offset", get: { $0 }, make: { $0 })
private let readingCodec: RuntimeValueCodec<Reading> = integerCodec(
    "celsius", get: \.celsius, make: { Reading(celsius: $0) }
)

/// A codec that writes a text of `count` characters as the whole value.
private let textCodec = RuntimeValueCodec<Int>(
    encode: { count, writer in
        let text = [UInt8](repeating: UInt8(ascii: "a"), count: count)
        try text.withUnsafeBufferPointer { bytes in
            try writer.writeEncodedStringValue(ByteSlice(bytes: bytes.baseAddress!, length: bytes.count))
        }
    },
    decode: { bytes, _ in bytes.length }
)

/// What ``textCodec`` writes.
private func encodedText(_ count: Int, _ profile: WireProfile) -> [UInt8] {
    let content = [UInt8](repeating: UInt8(ascii: "a"), count: count)
    guard profile == .axoloty1CBOR else { return Array("\"".utf8) + content + Array("\"".utf8) }
    let head: [UInt8] = switch count {
    case ..<24: [0x60 | UInt8(count)]
    case ..<256: [0x78, UInt8(count)]
    case ..<65_536: [0x79, UInt8(count >> 8), UInt8(truncatingIfNeeded: count)]
    default: [0x7A] + [24, 16, 8, 0].map { UInt8(truncatingIfNeeded: count >> $0) }
    }
    return head + content
}

private struct Sensor: Sendable {
    let id: UUID16
}

private func writeString(_ writer: inout WireWriter, _ key: StaticString, _ value: String) throws {
    var copy = value
    try copy.withUTF8 { bytes in
        try writer.writeStringField(key, ByteSlice(bytes: bytes.baseAddress!, length: bytes.count))
    }
}

private let sensorCodec = RuntimeValueCodec<Sensor>.object(
    encode: { sensor, writer in
        try writer.beginObject()
        try writeString(&writer, "coreType", "CoatyObject")
        try writer.writeComma()
        try writeString(&writer, "name", "probe")
        try writer.writeComma()
        try writer.writeUUIDField("objectId", sensor.id)
        try writer.writeComma()
        try writeString(&writer, "objectType", "com.example.Sensor")
        try writer.endObject()
    },
    decode: { reader, _ in
        guard let id = reader.readUUID("objectId") else { throw CodecFailure() }
        return Sensor(id: id)
    }
)

/// A channel whose object is the test sensor and whose private data is a reading.
private func temperatureChannel(
    _ identifier: String = "temperature"
) throws -> RuntimeChannelContract<Sensor, Reading> {
    try RuntimeChannelContract(identifier: identifier, object: sensorCodec, privateData: readingCodec)
}

/// The test sensor object in the encoding of `profile`.
private func sensorBytes(_ id: UUID16, _ profile: WireProfile) -> [UInt8] {
    profile == .coaty3JSON
        ? Array(#"{"coreType":"CoatyObject","name":"probe","objectId":"\#(sensorID)","objectType":"com.example.Sensor"}"#.utf8)
        : cborMap([
            ("name", cborText("probe")),
            ("coreType", cborText("CoatyObject")),
            ("objectId", cborUUID(id)),
            ("objectType", cborText("com.example.Sensor")),
        ])
}

private func readContract() throws -> RuntimeCallContract<Int, Reading> {
    try RuntimeCallContract(operation: "thermometer.read", parameters: offsetCodec, output: readingCodec)
}

// MARK: - Expected bytes

private func cborHead(_ major: UInt8, _ length: Int) -> [UInt8] {
    precondition(length < 256)
    return length < 24 ? [major << 5 | UInt8(length)] : [major << 5 | 24, UInt8(length)]
}

private func cborText(_ value: String) -> [UInt8] {
    cborHead(3, value.utf8.count) + Array(value.utf8)
}

/// Pairs must already be in deterministic key order.
private func cborMap(_ pairs: [(String, [UInt8])]) -> [UInt8] {
    pairs.reduce(cborHead(5, pairs.count)) { $0 + cborText($1.0) + $1.1 }
}

private func cborInt(_ value: Int) -> [UInt8] { cborHead(0, value) }

private func cborUUID(_ value: UUID16) -> [UInt8] {
    let b = value.bytes
    return [0xD8, 0x25, 0x50, b.0, b.1, b.2, b.3, b.4, b.5, b.6, b.7,
            b.8, b.9, b.10, b.11, b.12, b.13, b.14, b.15]
}

/// One integer object in the encoding of `profile`.
private func object(_ key: String, _ value: Int, _ profile: WireProfile) -> [UInt8] {
    profile == .coaty3JSON ? Array(#"{"\#(key)":\#(value)}"#.utf8) : cborMap([(key, cborInt(value))])
}

/// An envelope with one member.
private func wrapped(_ key: String, _ value: [UInt8], _ profile: WireProfile) -> [UInt8] {
    profile == .coaty3JSON ? Array(#"{"\#(key)":"#.utf8) + value + Array("}".utf8) : cborMap([(key, value)])
}

private let profiles: [WireProfile] = [.coaty3JSON, .axoloty1CBOR]

private func codec(_ profile: WireProfile) -> WireCodec {
    WireCodec(profile: profile, maximumPayloadBytes: WireBufferConfig.maxPayloadSize)
}

// MARK: - Fixtures

private struct Node: Sendable {
    let transport: TestTransport
    let runtime: AxolotyRuntime

    init(
        _ source: String, profile: WireProfile,
        configure: (inout RuntimeBuilder) throws -> Void = { _ in }
    ) async throws {
        var builder = try RuntimeBuilder(sourceID: try #require(UUID16(parsing: source)), namespace: "test")
        try configure(&builder)
        transport = TestTransport(wireProfile: profile)
        runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
    }

    func published(_ event: String, count: Int = 1) async throws -> [RuntimeOutboundMessage] {
        let transport = transport
        try await waitUntil("\(count) published \(event)") {
            await transport.publications().filter { routeEventType($0.route) == event }.count >= count
        }
        return await transport.publications().filter { routeEventType($0.route) == event }
    }

    func deliver(_ message: RuntimeOutboundMessage) async {
        await transport.deliver(.profile(route: message.route, payload: message.payload, nowMS: monotonicNowMS()))
    }

    /// Delivers one inbound Call of the test operation and requires admission.
    func call(_ payload: [UInt8], _ profile: WireProfile) async {
        let prefix = profile == .coaty3JSON ? "coaty/3" : "axoloty/1"
        #expect(await runtime.receive(.profile(
            route: "\(prefix)/test/CLL:thermometer.read/\(requesterID)/00000000-0000-4000-8000-000000000001",
            payload: payload, nowMS: monotonicNowMS()
        )) == .accepted)
    }

    /// Delivers a reply to a published request and waits until it was processed.
    func reply(to request: RuntimeOutboundMessage, payload: [UInt8], from source: String = responderID) async throws {
        // The route starts with the profile prefix and the namespace.
        let namespace = request.route.split(separator: "/").prefix(3).joined(separator: "/")
        let correlation = request.route.split(separator: "/").last ?? ""
        let runtime = runtime
        let before = await runtime.diagnosticsSnapshot().responsesReceived
        await transport.deliver(.profile(
            route: "\(namespace)/RTN/\(source)/\(correlation)", payload: payload, nowMS: monotonicNowMS()
        ))
        try await waitUntil("reply processed") { await runtime.diagnosticsSnapshot().responsesReceived > before }
    }
}

/// A requester and a typed responder joined by hand.
private struct Pair: Sendable {
    let requester: Node
    let responder: Node

    init(
        profile: WireProfile, configure: (inout RuntimeBuilder) throws -> Void
    ) async throws {
        requester = try await Node(requesterID, profile: profile)
        responder = try await Node(responderID, profile: profile, configure: configure)
    }

    /// Carries the `count`th Call to the responder.
    func forwardCall(_ count: Int = 1) async throws {
        let call = try await requester.published("CLL", count: count)[count - 1]
        await responder.deliver(call)
    }

    /// Carries the `count`th Return back to the requester.
    func forwardReturn(_ count: Int = 1) async throws {
        let reply = try await responder.published("RTN", count: count)[count - 1]
        await requester.deliver(reply)
    }

    func close() async {
        await requester.runtime.close()
        await responder.runtime.close()
    }
}

extension AxolotyRuntimeTests {
    // MARK: - Codecs

    @Test("an object codec round-trips on each profile", arguments: profiles)
    func contractObjectCodec(profile: WireProfile) throws {
        let wire = codec(profile)
        let bytes = try RuntimeContractWire.encodeValue(Reading(celsius: 21), using: readingCodec, wire: wire)
        #expect(bytes == object("celsius", 21, profile))
        let decoded = try bytes.withUnsafeBufferPointer { buffer in
            try readingCodec.decodeValue(ByteSlice(bytes: buffer.baseAddress!, length: buffer.count), wire)
        }
        #expect(decoded == Reading(celsius: 21))
    }

    @Test("encoded bytes pass through unchanged, with unknown fields and number lexemes", arguments: profiles)
    func contractEncodedCodec(profile: WireProfile) throws {
        let wire = codec(profile)
        // CBOR carries a float as its own item; JSON keeps the written digits.
        let value: [UInt8] = profile == .coaty3JSON
            ? Array(#"{"z":1.50e+1,"unknown":{"deep":[true,null]},"a":100000000000000000001}"#.utf8)
            : cborMap([("z", [0xFB, 0x40, 0x2E, 0, 0, 0, 0, 0, 0]), ("unknown", cborMap([("deep", [0xF6])]))])
        let bytes = try RuntimeContractWire.encodeValue(value, using: .encoded, wire: wire)
        #expect(bytes == value)
        let decoded = try value.withUnsafeBufferPointer { buffer in
            try RuntimeValueCodec.encoded.decodeValue(
                ByteSlice(bytes: buffer.baseAddress!, length: buffer.count), wire
            )
        }
        #expect(decoded == value)
    }

    @Test("a codec that does not write exactly one value is not encodable", arguments: profiles)
    func contractCodecOutput(profile: WireProfile) throws {
        let wire = codec(profile)
        let foreign: [UInt8] = profile == .coaty3JSON ? cborMap([("a", cborInt(1))]) : Array(#"{"a":1}"#.utf8)
        let encoders: [(String, @Sendable (Int, inout WireWriter) throws -> Void)] = [
            ("nothing", { _, _ in }),
            ("two values", { _, writer in
                try writer.beginObject()
                try writer.endObject()
                try writer.beginObject()
                try writer.endObject()
            }),
            ("unclosed object", { _, writer in try writer.beginObject() }),
            ("unclosed array", { _, writer in try writer.beginArray() }),
            ("tagged unclosed object", { _, writer in
                if writer.profile == .axoloty1CBOR { try writer.writeTag(1) }
                try writer.beginObject()
            }),
            ("missing value", { _, writer in
                try writer.beginObject()
                try writer.writeKey("a")
                try writer.endObject()
            }),
            ("thrown", { _, _ in throw CodecFailure() }),
            ("overflow", { _, writer in
                while true { try writer.writeInt(1_000_000) }
            }),
        ]
        for (name, encode) in encoders {
            let failing = RuntimeValueCodec<Int>(encode: encode) { _, _ in 0 }
            #expect(throws: RuntimeContractError.self, "\(name)") {
                _ = try RuntimeContractWire.encodeValue(0, using: failing, wire: wire)
            }
        }
        #expect(throws: RuntimeContractError.self) {
            _ = try RuntimeContractWire.encodeValue(foreign, using: .encoded, wire: wire)
        }
        #expect(throws: RuntimeContractError.self) {
            _ = try RuntimeContractWire.encodeValue([], using: .encoded, wire: wire)
        }
    }

    // The limits are on both sides of 64 KiB, where the encoding buffer changes.
    @Test(
        "a value is encoded up to the payload limit and not past it",
        arguments: profiles, [2_048, 65_536, 65_537, 8 * 1024 * 1024]
    )
    func contractEncodingLimit(profile: WireProfile, limit: Int) throws {
        let wire = WireCodec(profile: profile, maximumPayloadBytes: limit)
        // Two quotes in JSON, and the head of a text of this length in CBOR.
        let overhead = profile == .coaty3JSON ? 2 : limit <= 65_538 ? 3 : 5
        let small = try RuntimeContractWire.encodeValue(30, using: textCodec, wire: wire)
        #expect(small == encodedText(30, profile))

        let largest = try RuntimeContractWire.encodeValue(limit - overhead, using: textCodec, wire: wire)
        #expect(largest.count == limit)
        // Compared apart, so that a failure does not print megabytes.
        let isExpected = largest == encodedText(limit - overhead, profile)
        #expect(isExpected)

        do throws(RuntimeContractError) {
            _ = try RuntimeContractWire.encodeValue(limit - overhead + 1, using: textCodec, wire: wire)
            Issue.record("expected a failure")
        } catch {
            guard case .notEncodable(let reason) = error else {
                Issue.record("unexpected error: \(String(describing: error))")
                return
            }
            #expect(reason == "the value codec failed: bufferOverflow")
        }
    }

    // MARK: - Names

    @Test(
        "an invalid contract name throws at construction and is rejected at submission",
        arguments: ["", "a/b", "a#", "a+", "a^", "a@", "a\0", String(repeating: "x", count: 129)]
    )
    func contractNames(name: String) async throws {
        #expect(throws: AxolotyError.self) {
            _ = try RuntimeCallContract(operation: name, parameters: offsetCodec, output: readingCodec)
        }
        #expect(throws: AxolotyError.self) {
            _ = try temperatureChannel(name)
        }
        #expect(throws: AxolotyError.self) {
            _ = try RuntimeChannelContract(identifier: name, object: sensorCodec)
        }
        #expect(throws: AxolotyError.self) {
            _ = try RuntimeObjectContract(objectType: name, object: sensorCodec)
        }
        let node = try await Node(requesterID, profile: .coaty3JSON)
        let payload = Array(#"{"privateData":{}}"#.utf8)
        #expect(await node.runtime.publish(.channel(identifier: name, payload: payload))
            == .rejected(.invalidOperationName))
        #expect(await node.runtime.request(.call(
            correlationID: .zero, operation: name, payload: Array("{}".utf8), timeoutMS: 1_000
        )) == .rejected(.invalidOperationName))
        // An object type reaches the route through the payload.
        if !name.isEmpty, !name.contains("\0") {
            let advertised = Array(#"{"object":{"objectId":"\#(sensorID)","coreType":"CoatyObject","objectType":"\#(name)","name":"n"}}"#.utf8)
            #expect(await node.runtime.publish(.advertise(advertised)) != .accepted)
        }
        await node.runtime.close()
    }

    @Test("a leading colon is valid in an object type only")
    func contractLeadingColon() throws {
        _ = try RuntimeObjectContract(objectType: ":x", object: sensorCodec)
        #expect(throws: AxolotyError.self) {
            _ = try RuntimeChannelContract(identifier: ":x", object: sensorCodec)
        }
    }

    // MARK: - Wire bytes

    @Test("contracts publish the existing event envelopes", arguments: profiles)
    func contractWireBytes(profile: WireProfile) async throws {
        let id = try #require(UUID16(parsing: sensorID))
        let node = try await Node(requesterID, profile: profile)
        let runtime = node.runtime
        let sensors = try RuntimeObjectContract(objectType: "com.example.Sensor", object: sensorCodec)
        try await runtime.publish(sensors.advertisement(Sensor(id: id)))

        let sensorObject = sensorBytes(id, profile)
        // One publication on the core type route, one on the object type route.
        let advertised = try await node.published("ADV", count: 2)
        #expect(advertised.map(\.payload) == Array(repeating: wrapped("object", sensorObject, profile), count: 2))
        let contract = try readContract()
        let call = Task { try await runtime.collect(contract.request(1), limit: 1, deadline: later()) }
        let request = try await node.published("CLL")[0]
        #expect(request.route.contains("/CLL:thermometer.read/"))
        #expect(request.payload == wrapped("parameters", object("offset", 1, profile), profile))
        try await node.reply(to: request, payload: wrapped("result", object("celsius", 3, profile), profile))
        #expect(try await call.value.replies.map { try $0.get() } == [Reading(celsius: 3)])
        await runtime.close()
    }

    @Test("a Channel carries an object, and private data only when given", arguments: profiles)
    func contractChannelBytes(profile: WireProfile) async throws {
        let id = try #require(UUID16(parsing: sensorID))
        let node = try await Node(requesterID, profile: profile)
        let channel = try temperatureChannel()
        let marker = try RuntimeChannelContract(identifier: "temperature", object: sensorCodec)
        let publications = [
            channel.publication(Sensor(id: id), privateData: Reading(celsius: 22)),
            channel.publication(Sensor(id: id)),
            marker.publication(Sensor(id: id)),
        ]
        for publication in publications {
            try await node.runtime.publish(publication)
        }
        let published = try await node.published("CHN", count: 3)
        #expect(published.allSatisfy { $0.route.contains("/CHN:temperature/") })
        let sensor = sensorBytes(id, profile)
        let reading = object("celsius", 22, profile)
        // The member names and order are those of `ChannelEventData.toJsonObject`,
        // which omits an undefined `objects` or `privateData` when serialized.
        let bare = wrapped("object", sensor, profile)
        let full = profile == .coaty3JSON
            ? Array(#"{"object":"#.utf8) + sensor + Array(#","privateData":"#.utf8) + reading + Array("}".utf8)
            : cborMap([("object", sensor), ("privateData", reading)])
        #expect(published.map(\.payload) == [full, bare, bare])
        await node.runtime.close()
    }

    @Test("an object or private data CoatyJS would reject is not published", arguments: profiles)
    func contractChannelInvalid(profile: WireProfile) async throws {
        let node = try await Node(requesterID, profile: profile)
        let id = try #require(UUID16(parsing: sensorID))
        let identifier = profile == .coaty3JSON ? Array(#""\#(sensorID)""#.utf8) : cborUUID(id)
        let text: (String) -> [UInt8] = { profile == .coaty3JSON ? Array(#""\#($0)""#.utf8) : cborText($0) }
        let null: [UInt8] = profile == .coaty3JSON ? Array("null".utf8) : [0xF6]
        let valid: [(String, [UInt8])] = [
            ("name", text("")),
            ("coreType", text("CoatyObject")),
            ("objectId", identifier),
            ("objectType", text("com.example.Sensor")),
        ]
        // Keys stay in deterministic CBOR order.
        func encoded(_ fields: [(String, [UInt8])]) -> [UInt8] {
            let ordered = fields.sorted { ($0.0.utf8.count, $0.0) < ($1.0.utf8.count, $1.0) }
            guard profile == .coaty3JSON else { return cborMap(ordered) }
            let members = ordered.map { Array(#""\#($0.0)":"#.utf8) + $0.1 }
            return Array("{".utf8) + Array(members.joined(separator: Array(",".utf8))) + Array("}".utf8)
        }
        let channel = try RuntimeChannelContract(identifier: "c", object: .encoded, privateData: .encoded)
        let advertised = try RuntimeObjectContract(objectType: "com.example.Sensor", object: .encoded)
        var objects: [[UInt8]] = []
        for missing in ["name", "coreType", "objectId", "objectType"] {
            objects.append(encoded(valid.filter { $0.0 != missing }))
        }
        for (key, value) in [
            ("coreType", text("Unknown")), ("objectId", text("x")), ("objectType", text("")),
            ("externalId", null), ("parentObjectId", text("")), ("locationId", text("")), ("isDeactivated", text("no")),
        ] {
            objects.append(encoded(valid.filter { $0.0 != key } + [(key, value)]))
        }
        var invalid = objects.map { channel.publication($0) } + objects.map { advertised.advertisement($0) }
        invalid.append(channel.publication(encoded(valid), privateData: text("scalar")))
        for publication in invalid {
            await #expect(throws: RuntimePublicationError.self) {
                try await node.runtime.publish(publication)
            }
        }
        #expect(await node.transport.sentCount() == 0)
        // The unchanged object is accepted, so each rejection has its own cause.
        try await node.runtime.publish(channel.publication(encoded(valid)))
        try await node.runtime.publish(advertised.advertisement(encoded(valid)))
        await node.runtime.close()
    }

    @Test("an advertised object of another objectType is not published", arguments: profiles)
    func contractAdvertisementType(profile: WireProfile) async throws {
        let node = try await Node(requesterID, profile: profile)
        let id = try #require(UUID16(parsing: sensorID))
        let other = try RuntimeObjectContract(objectType: "com.example.Other", object: sensorCodec)
        do throws(RuntimePublicationError) {
            try await node.runtime.publish(other.advertisement(Sensor(id: id)))
            Issue.record("expected a failure")
        } catch {
            #expect(String(describing: error).contains("objectType"))
        }
        #expect(await node.transport.sentCount() == 0)
        await node.runtime.close()
    }

    @Test("an object can be advertised, withdrawn and advertised again", arguments: profiles)
    func contractDeadvertisement(profile: WireProfile) async throws {
        let id = try #require(UUID16(parsing: sensorID))
        let node = try await Node(requesterID, profile: profile)
        let runtime = node.runtime
        let sensors = try RuntimeObjectContract(objectType: "com.example.Sensor", object: sensorCodec)
        let advertisement = sensors.advertisement(Sensor(id: id))
        let withdrawal = sensors.deadvertisement(objectID: id)
        let notAdvertised = RuntimePublicationError.notAdmitted(
            RuntimeAdmissionError(receipt: .rejected(.protocol(.malformedFrame)))
        )

        #expect(notAdvertised.userFriendlyMessage.contains("Deadvertise"))
        await #expect(throws: notAdvertised) { try await runtime.publish(withdrawal) }
        #expect(await node.transport.sentCount() == 0)
        try await runtime.publish(advertisement)
        try await runtime.publish(withdrawal)
        await #expect(throws: notAdvertised) { try await runtime.publish(withdrawal) }
        try await runtime.publish(advertisement)

        // Each advertisement has two routes, and the last one comes after the withdrawal.
        #expect(try await node.published("ADV", count: 4).count == 4)
        let withdrawn = try await node.published("DAD")
        let own = try RuntimeWirePayload.deadvertise(uuid: id, profile: profile)
        let literal = profile == .coaty3JSON
            ? Array(#"{"objectIds":["\#(sensorID)"]}"#.utf8)
            : cborMap([("objectIds", cborHead(4, 1) + cborUUID(id))])
        #expect(withdrawn.map(\.payload) == [own])
        #expect(own == literal)
        #expect(withdrawn.first?.route.hasSuffix("/DAD/\(requesterID)") == true)
        await runtime.close()
    }

    @Test("a typed responder publishes the existing Return envelope", arguments: profiles)
    func contractReturnBytes(profile: WireProfile) async throws {
        let contract = try readContract()
        let pair = try await Pair(profile: profile) { builder in
            try builder.respond(to: contract) { call in .response(Reading(celsius: 21 + call.parameters)) }
        }
        let runtime = pair.requester.runtime
        let call = Task { try await runtime.first(contract.request(1), deadline: later()) }
        try await pair.forwardCall()
        let returned = try await pair.responder.published("RTN")[0]
        #expect(returned.payload == wrapped("result", object("celsius", 22, profile), profile))
        await pair.requester.deliver(returned)
        _ = try await call.value
        await pair.close()
    }

    // MARK: - End to end

    @Test("a typed responder answers typed first and collect", arguments: profiles)
    func contractEndToEnd(profile: WireProfile) async throws {
        let contract = try readContract()
        let callerID = try #require(UUID16(parsing: requesterID))
        let pair = try await Pair(profile: profile) { builder in
            try builder.respond(to: contract) { call in
                .response(Reading(celsius: call.sourceID == callerID ? 21 + call.parameters : 0))
            }
        }
        let runtime = pair.requester.runtime
        let first = Task { try await runtime.first(contract.request(1), deadline: later()) }
        try await pair.forwardCall()
        try await pair.forwardReturn()
        let reply = try await first.value
        #expect(reply.value == Reading(celsius: 22))
        #expect(reply.context.sourceID == UUID16(parsing: responderID))

        let collect = Task { try await runtime.collect(contract.request(2), limit: 1, deadline: later()) }
        try await pair.forwardCall(2)
        try await pair.forwardReturn(2)
        let collected = try await collect.value
        #expect(collected.completion == .limitReached)
        #expect(try collected.replies.map { try $0.get() } == [Reading(celsius: 23)])
        await pair.close()
    }

    @Test("a remote error reaches accepting and the caller as a typed failure", arguments: profiles)
    func contractRemoteError(profile: WireProfile) async throws {
        let contract = try readContract()
        let pair = try await Pair(profile: profile) { builder in
            try builder.respond(to: contract) { _ in .remoteError(code: 503, message: "no \"sensor\"\n°") }
        }
        let runtime = pair.requester.runtime
        let expected = RuntimeTypedEventFailure.remote(code: 503, message: "no \"sensor\"\n°")
        let call = Task { () -> (RuntimeRequestError?, RuntimeTypedEventFailure?) in
            var seen: RuntimeTypedEventFailure?
            do throws(RuntimeRequestError) {
                _ = try await runtime.first(contract.request(1), accepting: { event in
                    if case .failure(let failure) = event.result { seen = failure }
                    return true
                }, deadline: later())
                return (nil, seen)
            } catch {
                return (error, seen)
            }
        }
        try await pair.forwardCall()
        try await pair.forwardReturn()
        let (error, seen) = await call.value
        #expect(seen == expected)
        guard case .replyFailed(expected, _) = error else {
            Issue.record("unexpected outcome: \(String(describing: error))")
            return
        }
        await pair.close()
    }

    @Test("noResponse sends no Return", arguments: profiles)
    func contractNoResponse(profile: WireProfile) async throws {
        let contract = try readContract()
        let gate = AsyncStream<Void>.makeStream()
        let pair = try await Pair(profile: profile) { builder in
            try builder.respond(to: contract) { _ in
                gate.continuation.yield()
                return .noResponse
            }
        }
        let runtime = pair.requester.runtime
        let call = Task { try await runtime.collect(contract.request(1), limit: 1, deadline: later()) }
        try await pair.forwardCall()
        var handled = gate.stream.makeAsyncIterator()
        _ = try await nextValue(&handled)
        // Stopping drains the handler, so its result was processed.
        await pair.responder.runtime.stop()
        #expect(await pair.responder.transport.publications().allSatisfy { routeEventType($0.route) != "RTN" })
        call.cancel()
        let collected = try await call.value
        #expect(collected.completion == .cancelled)
        #expect(collected.replies.isEmpty)
        await pair.close()
    }

    @Test(
        "undecodable parameters and an unencodable result raise handlerFailed and send no Return",
        arguments: profiles, [true, false]
    )
    func contractHandlerFailure(profile: WireProfile, badParameters: Bool) async throws {
        let refusing = RuntimeValueCodec<Reading>(
            encode: { _, _ in throw CodecFailure() },
            decode: { _, _ in throw CodecFailure() }
        )
        // Only one side fails per case.
        let contract = try RuntimeCallContract(
            operation: "thermometer.read", parameters: offsetCodec,
            output: badParameters ? readingCodec : refusing
        )
        let handled = Mutex(0)
        let responder = try await Node(responderID, profile: profile) { builder in
            try builder.respond(to: contract) { _ in
                handled.withLock { $0 += 1 }
                return .response(Reading(celsius: 1))
            }
        }
        var diagnostics = await responder.runtime.diagnostics().makeAsyncIterator()
        let parameters = object(badParameters ? "wrong" : "offset", 1, profile)
        await responder.call(wrapped("parameters", parameters, profile), profile)
        #expect(try await nextValue(&diagnostics).kind == .handlerFailed)
        #expect(handled.withLock { $0 } == (badParameters ? 0 : 1))
        #expect(await responder.transport.sentCount() == 0)
        await responder.runtime.close()
    }

    @Test("a throwing handler sends a generic error and keeps the detail local", arguments: profiles)
    func contractThrowingHandler(profile: WireProfile) async throws {
        struct SecretFailure: Error { let text = "password=1234" }
        let contract = try readContract()
        let pair = try await Pair(profile: profile) { builder in
            try builder.respond(to: contract) { _ in throw SecretFailure() }
        }
        var diagnostics = await pair.responder.runtime.diagnostics().makeAsyncIterator()
        let runtime = pair.requester.runtime
        let call = Task { try await runtime.collect(contract.request(1), limit: 1, deadline: later()) }
        try await pair.forwardCall()
        try await pair.forwardReturn()
        #expect(try await call.value.replies.map(\.result)
            == [.failure(.remote(code: -32603, message: "Internal error"))])
        let diagnostic = try await nextValue(&diagnostics)
        #expect(diagnostic.kind == .handlerFailed)
        #expect(diagnostic.detail.contains("SecretFailure"))
        await pair.close()
    }

    @Test("a cancelled handler raises handlerFailed and sends no Return", arguments: [false, true])
    func contractCancelledHandler(byShutdown: Bool) async throws {
        let contract = try readContract()
        let started = AsyncStream<Void>.makeStream()
        let responder = try await Node(responderID, profile: .coaty3JSON) { builder in
            try builder.respond(to: contract) { _ in
                started.continuation.yield()
                guard byShutdown else { throw CancellationError() }
                // The handler reports its own error after the shutdown cancelled it.
                try? await Task.sleep(for: .seconds(60))
                throw CodecFailure()
            }
        }
        var diagnostics = await responder.runtime.diagnostics().makeAsyncIterator()
        await responder.call(wrapped("parameters", object("offset", 1, .coaty3JSON), .coaty3JSON), .coaty3JSON)
        var starts = started.stream.makeAsyncIterator()
        _ = try await nextValue(&starts)
        if byShutdown { await responder.runtime.stop() }
        #expect(try await nextValue(&diagnostics).kind == .handlerFailed)
        #expect(await responder.transport.publications().allSatisfy { routeEventType($0.route) != "RTN" })
        await responder.runtime.close()
    }

    @Test("a typed responder runs four Calls at once within handlersInFlight", arguments: [(16, 4), (2, 2)])
    func contractConcurrentCalls(handlersInFlight: Int, expected: Int) async throws {
        let contract = try readContract()
        var builder = try RuntimeBuilder(
            sourceID: .zero, namespace: "test", capacities: try RuntimeCapacities(handlersInFlight: handlersInFlight)
        )
        let started = Mutex(0)
        try builder.respond(to: contract) { _ in
            started.withLock { $0 += 1 }
            try await Task.sleep(for: .seconds(60))
            return .noResponse
        }
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
        try await runtime.start()
        for number in 1...5 {
            #expect(await runtime.receive(.profile(
                route: "coaty/3/test/CLL:thermometer.read/\(requesterID)/00000000-0000-4000-8000-00000000000\(number)",
                payload: wrapped("parameters", object("offset", 1, .coaty3JSON), .coaty3JSON), nowMS: monotonicNowMS()
            )) == .accepted)
        }
        // Each Call was dispatched or refused before `receive` returned.
        #expect(await runtime.diagnosticsSnapshot().handlerSaturation == 5 - expected)
        try await waitUntil("handlers started") { started.withLock { $0 } == expected }
        await runtime.close()
    }

    @Test("a typed remote error has the raw handler's bytes", arguments: profiles)
    func contractRemoteErrorBytes(profile: WireProfile) async throws {
        let contract = try readContract()
        let message = "no \"sensor\" at a/b\n\u{1F321}"
        let typed = try await Node(responderID, profile: profile) { builder in
            try builder.respond(to: contract) { _ in .remoteError(code: 503, message: message) }
        }
        let raw = try await Node(responderID, profile: profile) { builder in
            try builder.respond(to: .call, operation: "thermometer.read") { _ in
                .remoteError(code: 503, message: message)
            }
        }
        let parameters = wrapped("parameters", object("offset", 1, profile), profile)
        await typed.call(parameters, profile)
        await raw.call(parameters, profile)
        let expected = try await raw.published("RTN")[0].payload
        #expect(try await typed.published("RTN")[0].payload == expected)
        await typed.runtime.close()
        await raw.runtime.close()
    }

    @Test("an error code beyond UInt16 reaches the caller", arguments: profiles)
    func contractNegativeErrorCode(profile: WireProfile) async throws {
        let contract = try readContract()
        let pair = try await Pair(profile: profile) { builder in
            try builder.respond(to: contract) { _ in .remoteError(code: -32602, message: "Invalid params") }
        }
        let runtime = pair.requester.runtime
        let call = Task { try await runtime.collect(contract.request(1), limit: 1, deadline: later()) }
        try await pair.forwardCall()
        try await pair.forwardReturn()
        #expect(try await call.value.replies.map(\.result)
            == [.failure(.remote(code: -32602, message: "Invalid params"))])
        await pair.close()
    }

    @Test("an oversized remote error raises handlerFailed and sends no Return", arguments: profiles)
    func contractOversizedRemoteError(profile: WireProfile) async throws {
        let contract = try readContract()
        let responder = try await Node(responderID, profile: profile) { builder in
            try builder.respond(to: contract) { _ in
                .remoteError(code: 1, message: String(repeating: "x", count: 1_024))
            }
        }
        var diagnostics = await responder.runtime.diagnostics().makeAsyncIterator()
        await responder.call(wrapped("parameters", object("offset", 1, profile), profile), profile)
        #expect(try await nextValue(&diagnostics).kind == .handlerFailed)
        #expect(await responder.transport.sentCount() == 0)
        await responder.runtime.close()
    }

    @Test("Call parameters may be a bare object, but not a filter alone", arguments: profiles)
    func contractBareParameters(profile: WireProfile) throws {
        let wire = codec(profile)
        let value = object("offset", 4, profile)
        for payload in [wrapped("parameters", value, profile), value] {
            #expect(try RuntimeContractWire.callParameters(payload, using: offsetCodec, wire: wire) == 4)
        }
        #expect(throws: RuntimeContractError.self) {
            _ = try RuntimeContractWire.callParameters(
                wrapped("filter", value, profile), using: offsetCodec, wire: wire
            )
        }
    }

    @Test("a null result goes to the codec and a null error is not a success", arguments: profiles)
    func contractNullReturn(profile: WireProfile) {
        let wire = codec(profile)
        let null: [UInt8] = profile == .coaty3JSON ? Array("null".utf8) : [0xF6]
        #expect(RuntimeContractWire.returnResult(
            wrapped("result", null, profile), using: .encoded, wire: wire
        ) == .success(null))
        // An object codec refuses the same result, and `.encoded` must not see
        // a bare payload behind a null error.
        for result in [
            RuntimeContractWire.returnResult(wrapped("result", null, profile), using: readingCodec, wire: wire)
                .map { _ in null },
            RuntimeContractWire.returnResult(wrapped("error", null, profile), using: .encoded, wire: wire),
        ] {
            guard case .failure(.undecodable) = result else {
                Issue.record("unexpected \(result)")
                continue
            }
        }
    }

    @Test("an object codec holds 24 fields on both profiles", arguments: profiles)
    func objectCodecFieldLimit(profile: WireProfile) throws {
        let wire = codec(profile)
        let objects = RuntimeValueCodec<[UInt8]>.object(
            encode: RuntimeValueCodec<[UInt8]>.encoded.encodeValue, decode: { _, _ in [] }
        )
        func fields(_ count: Int) -> [UInt8] {
            let keys = (10..<(10 + count)).map { "k\($0)" }
            guard profile == .coaty3JSON else {
                return cborHead(5, count) + keys.flatMap { cborText($0) + cborInt(1) }
            }
            return Array("{\(keys.map { "\"\($0)\":1" }.joined(separator: ","))}".utf8)
        }
        #expect(try RuntimeContractWire.encodeValue(fields(24), using: objects, wire: wire) == fields(24))
        #expect(RuntimeContractWire.returnResult(
            wrapped("result", fields(24), profile), using: objects, wire: wire
        ) == .success([]))
        do throws(RuntimeContractError) {
            _ = try RuntimeContractWire.encodeValue(fields(25), using: objects, wire: wire)
            Issue.record("encoded 25 fields")
        } catch {
            #expect(String(describing: error).contains("at most 24 top-level fields"))
        }
        let result = RuntimeContractWire.returnResult(
            wrapped("result", fields(25), profile), using: objects, wire: wire
        )
        guard case .failure(.undecodable(let reason)) = result else {
            Issue.record("decoded 25 fields")
            return
        }
        #expect(reason.contains("at most 24 top-level fields"))
    }

    @Test("an object holds at most the fields of its profile", arguments: profiles)
    func contractFieldLimit(profile: WireProfile) throws {
        let wire = WireCodec(profile: profile, maximumPayloadBytes: 16_384)
        let limit = profile == .coaty3JSON ? 256 : 24
        func encoded(_ count: Int) -> [UInt8] {
            let keys = count <= fieldKeys.count
                ? fieldKeys.prefix(count).map { "\($0)" } : (100..<(100 + count)).map { "k\($0)" }
            guard profile == .coaty3JSON else {
                return cborHead(5, count) + keys.flatMap { cborText($0) + cborInt(1) }
            }
            return Array("{\(keys.map { "\"\($0)\":1" }.joined(separator: ","))}".utf8)
        }
        let written = RuntimeValueCodec<Int>(
            encode: { count, writer in
                try writer.beginObject()
                for index in 0..<count {
                    if index > 0 { try writer.writeComma() }
                    try writer.writeKey(fieldKeys[index])
                    try writer.writeInt(1)
                }
                try writer.endObject()
            },
            decode: { _, _ in 0 }
        )
        #expect(try RuntimeContractWire.encodeValue(24, using: written, wire: wire) == encoded(24))
        if profile == .coaty3JSON {
            #expect(try RuntimeContractWire.encodeValue(25, using: written, wire: wire) == encoded(25))
        } else {
            expectFieldLimit(limit) { try RuntimeContractWire.encodeValue(25, using: written, wire: wire) }
        }
        #expect(try RuntimeContractWire.encodeValue(encoded(limit), using: .encoded, wire: wire) == encoded(limit))
        expectFieldLimit(limit) {
            try RuntimeContractWire.encodeValue(encoded(limit + 1), using: .encoded, wire: wire)
        }
    }

    private func expectFieldLimit(_ limit: Int, _ attempt: () throws -> [UInt8]) {
        #expect {
            _ = try attempt()
        } throws: { error in
            String(describing: error).contains("at most \(limit) top-level fields")
        }
    }

    @Test("a value that fits the limit while its envelope does not is not encodable", arguments: profiles)
    func contractEnvelopeLimit(profile: WireProfile) throws {
        let value = object("offset", 1, profile)
        let wire = WireCodec(profile: profile, maximumPayloadBytes: value.count + 1)
        #expect(try RuntimeContractWire.encodeValue(1, using: offsetCodec, wire: wire) == value)
        do throws(RuntimeContractError) {
            _ = try RuntimeContractWire.callPayload(1, using: offsetCodec, wire: wire)
            Issue.record("expected a failure")
        } catch {
            #expect(String(describing: error).contains("does not fit its event"))
        }
    }

    @Test("an earlier generic Call handler masks a later typed one", arguments: [true, false])
    func contractRegistrationOrder(genericFirst: Bool) async throws {
        let contract = try readContract()
        let generic = Array(#"{"result":{"celsius":1}}"#.utf8)
        let pair = try await Pair(profile: .coaty3JSON) { builder in
            if genericFirst { try builder.respond(to: .call) { _ in .response(generic) } }
            try builder.respond(to: contract) { _ in .response(Reading(celsius: 2)) }
            if !genericFirst { try builder.respond(to: .call) { _ in .response(generic) } }
        }
        let runtime = pair.requester.runtime
        let call = Task { try await runtime.first(contract.request(0), deadline: later()) }
        try await pair.forwardCall()
        try await pair.forwardReturn()
        #expect(try await call.value.value == Reading(celsius: genericFirst ? 1 : 2))
        await pair.close()
    }

    // MARK: - Replies from other producers

    @Test(
        "Return payloads decode defensively",
        arguments: [
            (#"{"error":{}}"#, RuntimeTypedEventFailure.remote(code: nil, message: nil)),
            (#"{"error":{"code":7}}"#, .remote(code: 7, message: nil)),
            (#"{"error":{"message":"m"}}"#, .remote(code: nil, message: "m")),
            (#"{"error":{"code":"7","message":8}}"#, .remote(code: nil, message: nil)),
            (#"{"error":{"code":1},"result":{"celsius":4}}"#, .remote(code: 1, message: nil)),
        ]
    )
    func contractRemoteShapes(payload: String, expected: RuntimeTypedEventFailure) {
        let result = RuntimeContractWire.returnResult(
            Array(payload.utf8), using: readingCodec, wire: codec(.coaty3JSON)
        )
        #expect(result == .failure(expected))
    }

    @Test("Return results may be enveloped or bare", arguments: profiles)
    func contractBareReturn(profile: WireProfile) {
        let wire = codec(profile)
        let value = object("celsius", 5, profile)
        for payload in [wrapped("result", value, profile), value] {
            #expect(RuntimeContractWire.returnResult(payload, using: readingCodec, wire: wire)
                == .success(Reading(celsius: 5)))
        }
        for payload in [object("other", 1, profile), wrapped("executionInfo", value, profile)] {
            guard case .failure(.undecodable) = RuntimeContractWire.returnResult(
                payload, using: readingCodec, wire: wire
            ) else {
                Issue.record("expected an undecodable reply")
                continue
            }
        }
    }

    @Test("an undecodable reply fails the request after accepting saw it", arguments: profiles)
    func contractUndecodableReply(profile: WireProfile) async throws {
        let contract = try readContract()
        let node = try await Node(requesterID, profile: profile)
        let runtime = node.runtime
        let call = Task { try await runtime.first(contract.request(1), deadline: later()) }
        let request = try await node.published("CLL")[0]
        try await node.reply(to: request, payload: wrapped("result", object("other", 1, profile), profile))
        do {
            _ = try await call.value
            Issue.record("expected a failure")
        } catch RuntimeRequestError.replyFailed(.undecodable, _) {
        }
        await runtime.close()
    }

    @Test("a request that cannot be encoded submits nothing", arguments: profiles)
    func contractRequestNotEncodable(profile: WireProfile) async throws {
        // Call parameters must be an object or an array.
        let scalar = RuntimeValueCodec<Int>(encode: { try $1.writeInt($0) }, decode: { _, _ in 0 })
        let contract = try RuntimeCallContract(operation: "a", parameters: scalar, output: readingCodec)
        let node = try await Node(requesterID, profile: profile)
        do throws(RuntimeRequestError) {
            _ = try await node.runtime.first(contract.request(1), deadline: later())
            Issue.record("expected a failure")
        } catch {
            guard case .notEncodable = error else {
                Issue.record("unexpected error: \(error)")
                return
            }
        }
        await #expect(throws: RuntimeRequestError.self) {
            _ = try await node.runtime.collect(contract.request(1), limit: 1, deadline: later())
        }
        #expect(await node.transport.sentCount() == 0)
        #expect(await node.runtime.diagnosticsSnapshot().pendingRequests == 0)
        await node.runtime.close()
    }

    // MARK: - Publications

    @Test("a publication is admitted, rejected or not encodable", arguments: profiles)
    func contractPublication(profile: WireProfile) async throws {
        let channel = try temperatureChannel()
        let sensor = Sensor(id: try #require(UUID16(parsing: sensorID)))
        let builder = try RuntimeBuilder(sourceID: .zero, namespace: "test")
        let transport = TestTransport(wireProfile: profile)
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)

        let refused = RuntimeAdmissionError(receipt: .rejected(.notRunning(.stopped)))
        await #expect(throws: RuntimePublicationError.notAdmitted(refused)) {
            try await runtime.publish(channel.publication(sensor))
        }
        #expect(await transport.sentCount() == 0)

        try await runtime.start()
        try await runtime.publish(channel.publication(sensor))
        try await waitUntil("published") { await transport.publications().count == 1 }

        // Channel private data must be an object.
        let scalar = RuntimeValueCodec<Int>(encode: { try $1.writeInt($0) }, decode: { _, _ in 0 })
        let invalid = try RuntimeChannelContract(identifier: "temperature", object: sensorCodec, privateData: scalar)
        do throws(RuntimePublicationError) {
            try await runtime.publish(invalid.publication(sensor, privateData: 1))
            Issue.record("expected a failure")
        } catch {
            guard case .notEncodable(let reason) = error else {
                Issue.record("unexpected error: \(String(describing: error))")
                return
            }
            // The cause follows the colon.
            #expect(reason.hasPrefix("the value does not fit its event: "))
            #expect(!reason.hasSuffix(": "))
        }
        #expect(await transport.sentCount() == 1)
        await runtime.close()
    }

    @Test("an error from a value codec is named in the reason", arguments: profiles)
    func contractCodecErrorReason(profile: WireProfile) throws {
        struct UnknownUnit: Error { let unit: String }
        let codec = RuntimeValueCodec<Int>(
            encode: { _, _ in throw UnknownUnit(unit: "furlong") }, decode: { _, _ in 0 }
        )
        do throws(RuntimeContractError) {
            _ = try RuntimeContractWire.encodeValue(
                1, using: codec, wire: WireCodec(profile: profile, maximumPayloadBytes: 256)
            )
            Issue.record("expected a failure")
        } catch {
            guard case .notEncodable(let reason) = error else {
                Issue.record("unexpected error: \(String(describing: error))")
                return
            }
            #expect(reason.contains("furlong"))
        }
    }

    @Test("an invocation's codec is not part of its value")
    func contractInvocationEquality() throws {
        func invocation(
            payload: UInt8 = 1, operation: String = "a", index: Int = 1, handler: UInt64 = 1,
            profile: WireProfile = .coaty3JSON
        ) throws -> RuntimeInvocation {
            RuntimeInvocation(
                action: .deliver(OwnedProtocolDelivery(
                    routingKey: try ProtocolRoutingKey(capability: .call, sourceID: .zero, correlationID: .zero),
                    deliveryKey: .capability(.call), routeClassification: .coaty, payload: [payload]
                )),
                operation: operation, registrationIndex: index, handlerID: handler, codec: codec(profile)
            )
        }
        let base = try invocation()
        #expect(try invocation(profile: .axoloty1CBOR) == base)
        #expect(try invocation(payload: 2) != base)
        #expect(try invocation(operation: "b") != base)
        #expect(try invocation(index: 2) != base)
        #expect(try invocation(handler: 2) != base)
    }
}
