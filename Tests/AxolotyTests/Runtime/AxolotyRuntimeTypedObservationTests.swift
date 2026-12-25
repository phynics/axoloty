// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
import AxolotyTestSupport
import AxolotyWire
import Testing

private let sensorType = "com.example.Sensor"
private let requesterID = "00000000-0000-4000-8000-00000000000a"
private let responderID = "00000000-0000-4000-8000-00000000000b"
private let sensorID = "00000000-0000-4000-8000-0000000000c1"
private let otherSensorID = "00000000-0000-4000-8000-0000000000c2"
private let thirdSensorID = "00000000-0000-4000-8000-0000000000c3"
private let sentinelSensorID = "00000000-0000-4000-8000-0000000000c4"
private let typedProfiles: [WireProfile] = [.coaty3JSON, .axoloty1CBOR]

private struct CodecFailure: Error {}

private struct Sensor: Sendable, Equatable {
    let id: UUID16
}

private struct Reading: Sendable, Equatable {
    var celsius: Int
}

private func soon() -> ContinuousClock.Instant {
    ContinuousClock.now.advanced(by: .seconds(20))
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

private func sensorCodec(type: String) -> RuntimeValueCodec<Sensor> {
    .object(
        encode: { sensor, writer in
            try writer.beginObject()
            try writeString(&writer, "coreType", "CoatyObject")
            try writer.writeComma()
            try writeString(&writer, "name", "probe")
            try writer.writeComma()
            try writer.writeUUIDField("objectId", sensor.id)
            try writer.writeComma()
            try writeString(&writer, "objectType", type)
            try writer.endObject()
        },
        decode: { reader, _ in
            guard let id = reader.readUUID("objectId") else { throw CodecFailure() }
            return Sensor(id: id)
        }
    )
}

private let typedSensorCodec = sensorCodec(type: sensorType)

private let typedReadingCodec = RuntimeValueCodec<Reading>.object(
    encode: { reading, writer in
        try writer.beginObject()
        try writer.writeIntField("celsius", reading.celsius)
        try writer.endObject()
    },
    decode: { reader, _ in
        guard let celsius = reader.readInt("celsius") else { throw CodecFailure() }
        return Reading(celsius: celsius)
    }
)

private func sensorContract() throws -> RuntimeObjectContract<Sensor> {
    try RuntimeObjectContract(objectType: sensorType, object: typedSensorCodec)
}

private func failureReason<Value>(_ event: RuntimeTypedEvent<Value>) -> String? {
    guard case .failure(.undecodable(let reason)) = event.result else { return nil }
    return reason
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

private func text(_ value: String, _ profile: WireProfile) -> [UInt8] {
    profile == .coaty3JSON ? Array(#""\#(value)""#.utf8) : cborText(value)
}

private func cborOrJSONArray(_ items: [[UInt8]], _ profile: WireProfile) -> [UInt8] {
    profile == .coaty3JSON
        ? Array("[".utf8) + Array(items.joined(separator: Array(",".utf8))) + Array("]".utf8)
        : items.reduce(cborHead(4, items.count), +)
}

private func textArray(_ values: [String], _ profile: WireProfile) -> [UInt8] {
    cborOrJSONArray(values.map { text($0, profile) }, profile)
}

private func emptyObject(_ profile: WireProfile) -> [UInt8] {
    profile == .coaty3JSON ? Array("{}".utf8) : cborMap([])
}

private func wrapped(_ key: String, _ value: [UInt8], _ profile: WireProfile) -> [UInt8] {
    profile == .coaty3JSON ? Array(#"{"\#(key)":"#.utf8) + value + Array("}".utf8) : cborMap([(key, value)])
}

private func pair(_ first: (String, [UInt8]), _ second: (String, [UInt8]), _ profile: WireProfile) -> [UInt8] {
    profile == .coaty3JSON
        ? Array(#"{"\#(first.0)":"#.utf8) + first.1 + Array(#","\#(second.0)":"#.utf8) + second.1 + Array("}".utf8)
        : cborMap([first, second])
}

private func sensorObject(_ id: String, _ type: String, _ profile: WireProfile) -> [UInt8] {
    guard profile == .axoloty1CBOR else {
        return Array(#"{"coreType":"CoatyObject","name":"probe","objectId":"\#(id)","objectType":"\#(type)"}"#.utf8)
    }
    let value = UUID16(parsing: id)!.bytes
    let tagged: [UInt8] = [0xD8, 0x25, 0x50] + withUnsafeBytes(of: value) { Array($0) }
    return cborMap([
        ("name", cborText("probe")),
        ("coreType", cborText("CoatyObject")),
        ("objectId", tagged),
        ("objectType", cborText(type)),
    ])
}

// The end-to-end example in "Typed contracts" of docs/API.md. Keep them in step.
private func announceAndDiscover(
    _ runtime: AxolotyRuntime,
    thermometers: RuntimeObjectContract<Sensor>,
    sensor: Sensor,
    deadline: ContinuousClock.Instant
) async throws -> [Sensor] {
    try await runtime.withRunning { running in
        try await running.publish(thermometers.advertisement(sensor))
        let found = try await running.collect(thermometers.discovery(), limit: 1, deadline: deadline)
        return try found.replies.map { try $0.get() }
    }
}

// MARK: - Fixtures

private struct TypedNode: Sendable {
    let transport: TestTransport
    let runtime: AxolotyRuntime

    init(
        _ source: String, profile: WireProfile, hasIdentity: Bool = false,
        configure: (inout RuntimeBuilder) throws -> Void = { _ in }
    ) async throws {
        let sourceID = try uuid(source)
        let identity = try hasIdentity ? RuntimeIdentity(id: sourceID, name: "node") : nil
        var builder = try RuntimeBuilder(sourceID: sourceID, namespace: "test", identity: identity)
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

    /// Carries the `number`th published `event` to `other`.
    func forward(_ event: String, _ number: Int, to other: TypedNode) async throws {
        let message = try await published(event, count: number)[number - 1]
        _ = await other.receive(message)
    }

    @discardableResult
    func receive(_ message: RuntimeOutboundMessage) async -> RuntimeReceipt {
        await runtime.receive(.profile(route: message.route, payload: message.payload, nowMS: monotonicNowMS()))
    }

    func receive(_ route: String, _ payload: [UInt8]) async {
        _ = await runtime.receive(.profile(route: route, payload: payload, nowMS: monotonicNowMS()))
    }

    func advertise(_ id: String, type: String, profile: WireProfile) async {
        let prefix = profile == .coaty3JSON ? "coaty/3" : "axoloty/1"
        await receive(
            "\(prefix)/test/ADV:CoatyObject/\(responderID)",
            wrapped("object", sensorObject(id, type, profile), profile)
        )
    }

    /// Delivers a reply to a published request and waits until it was processed.
    func reply(to request: RuntimeOutboundMessage, payload: [UInt8], event: String) async throws {
        // The route starts with the profile prefix and the namespace.
        let namespace = request.route.split(separator: "/").prefix(3).joined(separator: "/")
        let correlation = request.route.split(separator: "/").last ?? ""
        #expect(await runtime.receive(.profile(
            route: "\(namespace)/\(event)/\(responderID)/\(correlation)", payload: payload, nowMS: monotonicNowMS()
        )) == .accepted)
    }
}

extension AxolotyRuntimeTests {
    // MARK: - Object requests

    @Test("object requests publish exactly the CoatyJS event members", arguments: typedProfiles)
    func objectRequestBytes(profile: WireProfile) async throws {
        let node = try await TypedNode(requesterID, profile: profile)
        let runtime = node.runtime
        let sensors = try sensorContract()
        let id = try uuid(sensorID)

        let requests: [(String, Int, [UInt8], @Sendable () async throws -> Void)] = [
            ("DSC", 1, wrapped("objectTypes", textArray([sensorType], profile), profile), {
                _ = try await runtime.collect(sensors.discovery(), limit: 1, deadline: soon())
            }),
            ("DSC", 2, wrapped("objectId", text(sensorID, profile), profile), {
                _ = try await runtime.collect(sensors.discovery(objectID: id), limit: 1, deadline: soon())
            }),
            ("QRY", 1, wrapped("objectTypes", textArray([sensorType], profile), profile), {
                _ = try await runtime.collect(sensors.query(), limit: 1, deadline: soon())
            }),
            // A type that is not canonical goes out on two routes.
            ("UPD", 2, wrapped("object", sensorObject(sensorID, sensorType, profile), profile), {
                _ = try await runtime.collect(sensors.update(Sensor(id: id)), limit: 1, deadline: soon())
            }),
        ]
        for (event, count, payload, send) in requests {
            let call = Task { try await send() }
            let published = try await node.published(event, count: count)
            #expect(published.last?.payload == payload, "\(event)")
            call.cancel()
            _ = try? await call.value
        }
        let updates = try await node.published("UPD", count: 2)
        #expect(updates[0].route.contains("/UPD:CoatyObject/"))
        #expect(updates[1].route.contains("/UPD::\(sensorType)/"))
        #expect(updates[0].route.split(separator: "/").last != updates[1].route.split(separator: "/").last)
        await runtime.close()
    }

    @Test("discovery and query collect replies from a responder", arguments: typedProfiles)
    func objectRequestsEndToEnd(profile: WireProfile) async throws {
        let sensors = try sensorContract()
        let id = try uuid(sensorID)
        let resolve = wrapped("object", sensorObject(sensorID, sensorType, profile), profile)
        let retrieve = wrapped(
            "objects", cborOrJSONArray([sensorObject(sensorID, sensorType, profile),
                                        sensorObject(otherSensorID, sensorType, profile)], profile), profile
        )
        let requester = try await TypedNode(requesterID, profile: profile)
        let responder = try await TypedNode(responderID, profile: profile) { builder in
            try builder.respond(to: .discover) { _ in .response(resolve) }
            try builder.respond(to: .query) { _ in .response(retrieve) }
        }
        let runtime = requester.runtime

        let discovered = Task { try await runtime.first(sensors.discovery(), deadline: soon()).value }
        try await requester.forward("DSC", 1, to: responder)
        try await responder.forward("RSV", 1, to: requester)
        #expect(try await discovered.value == Sensor(id: id))

        let byID = Task { try await runtime.first(sensors.discovery(objectID: id), deadline: soon()).value }
        try await requester.forward("DSC", 2, to: responder)
        try await responder.forward("RSV", 2, to: requester)
        #expect(try await byID.value == Sensor(id: id))

        let queried = Task { try await runtime.first(sensors.query(), deadline: soon()).value }
        try await requester.forward("QRY", 1, to: responder)
        try await responder.forward("RTV", 1, to: requester)
        #expect(try await queried.value == [Sensor(id: id), Sensor(id: try uuid(otherSensorID))])

        await requester.runtime.close()
        await responder.runtime.close()
    }

    @Test("an Update reaches a responder and its Complete is typed", arguments: typedProfiles)
    func objectUpdateEndToEnd(profile: WireProfile) async throws {
        let sensors = try sensorContract()
        let id = try uuid(sensorID)
        let complete = wrapped("object", sensorObject(sensorID, sensorType, profile), profile)
        let requester = try await TypedNode(requesterID, profile: profile)
        let responder = try await TypedNode(responderID, profile: profile) { builder in
            try builder.respond(to: .update) { _ in .response(complete) }
        }
        let runtime = requester.runtime
        let updated = Task { try await runtime.collect(sensors.update(Sensor(id: id)), limit: 2, deadline: soon()) }
        // A provider receives both routes, so it completes each correlation. The
        // raw responder runs one handler at a time, so wait for each Complete.
        for copy in 1...2 {
            try await requester.forward("UPD", copy, to: responder)
            try await responder.forward("CPL", copy, to: requester)
        }
        let replies = try await updated.value
        #expect(replies.completion == .limitReached)
        #expect(try replies.replies.map { try $0.get() } == [Sensor(id: id), Sensor(id: id)])
        await requester.runtime.close()
        await responder.runtime.close()
    }

    @Test("a Complete without an object is nil, and a bare object is read", arguments: typedProfiles)
    func objectCompleteShapes(profile: WireProfile) async throws {
        let node = try await TypedNode(requesterID, profile: profile)
        let runtime = node.runtime
        let sensors = try sensorContract()
        let id = try uuid(sensorID)
        let bare = sensorObject(sensorID, sensorType, profile)
        let cases: [([UInt8], Sensor?)] = [
            (emptyObject(profile), nil),
            (wrapped("privateData", emptyObject(profile), profile), nil),
            (bare, Sensor(id: id)),
        ]
        for (index, entry) in cases.enumerated() {
            let update = Task { try await runtime.first(sensors.update(Sensor(id: id)), deadline: soon()).value }
            // The reply on the second correlation belongs to the same request.
            let request = try await node.published("UPD", count: 2 * index + 2)[2 * index + 1]
            try await node.reply(to: request, payload: entry.0, event: "CPL")
            #expect(try await update.value == entry.1)
        }
        await runtime.close()
    }

    @Test("undecodable and empty replies are explicit", arguments: typedProfiles)
    func objectReplyFailures(profile: WireProfile) async throws {
        let node = try await TypedNode(requesterID, profile: profile)
        let runtime = node.runtime
        let sensors = try sensorContract()
        let id = try uuid(sensorID)
        let other = sensorObject(sensorID, "com.example.Other", profile)
        let good = sensorObject(sensorID, sensorType, profile)
        let broken = profile == .coaty3JSON
            ? Array(#"{"objectType":"\#(sensorType)"}"#.utf8)
            : cborMap([("objectType", cborText(sensorType))])

        let resolved = Task {
            try await runtime.collect(sensors.discovery(), limit: 2, deadline: soon())
        }
        let discover = try await node.published("DSC")[0]
        try await node.reply(to: discover, payload: wrapped("object", other, profile), event: "RSV")
        try await node.reply(to: discover, payload: wrapped("object", broken, profile), event: "RSV")
        let failures = try await resolved.value.replies.map(failureReason)
        #expect(failures.count == 2)
        #expect(failures.first??.contains("objectType") == true)
        #expect(failures.last??.isEmpty == false)

        // One refused element fails the whole Retrieve.
        let queried = Task { try await runtime.collect(sensors.query(), limit: 3, deadline: soon()) }
        let query = try await node.published("QRY")[0]
        for objects in [cborOrJSONArray([good, other], profile), cborOrJSONArray([], profile), good] {
            try await node.reply(to: query, payload: wrapped("objects", objects, profile), event: "RTV")
        }
        let retrieved = try await queried.value.replies
        #expect(retrieved.count == 3)
        #expect(failureReason(retrieved[0])?.contains("objectType") == true)
        #expect(try retrieved[1].get() == [])
        #expect(try retrieved[2].get() == [Sensor(id: id)])

        let completed = Task { try await runtime.first(sensors.update(Sensor(id: id)), deadline: soon()) }
        let update = try await node.published("UPD")[0]
        try await node.reply(to: update, payload: wrapped("object", other, profile), event: "CPL")
        await #expect(throws: RuntimeRequestError.self) { _ = try await completed.value }

        let silent = try await runtime.collect(
            sensors.discovery(), limit: 1, deadline: ContinuousClock.now.advanced(by: .milliseconds(20))
        )
        #expect(silent.replies.isEmpty)
        #expect(silent.completion == .deadlineExpired)
        await runtime.close()
    }

    @Test("an Update of an invalid object or another type submits nothing", arguments: typedProfiles)
    func objectUpdateInvalid(profile: WireProfile) async throws {
        let node = try await TypedNode(requesterID, profile: profile)
        let other = try RuntimeObjectContract(objectType: "com.example.Other", object: typedSensorCodec)
        let id = try uuid(sensorID)
        do throws(RuntimeRequestError) {
            _ = try await node.runtime.first(other.update(Sensor(id: id)), deadline: soon())
            Issue.record("expected a failure")
        } catch {
            guard case .notEncodable(let reason) = error else {
                Issue.record("unexpected \(error)")
                return
            }
            #expect(reason.contains("objectType"))
        }
        #expect(await node.transport.sentCount() == 0)
        await node.runtime.close()
    }

    @Test("a raw handler's remote error is a remote failure", arguments: typedProfiles)
    func objectRemoteErrors(profile: WireProfile) async throws {
        let sensors = try sensorContract()
        let id = try uuid(sensorID)
        let requester = try await TypedNode(requesterID, profile: profile)
        let responder = try await TypedNode(responderID, profile: profile) { builder in
            for selector in [RuntimeResponderSelector.discover, .query, .update] {
                try builder.respond(to: selector) { _ in .remoteError(code: 503, message: "busy \"now\"") }
            }
        }
        let runtime = requester.runtime
        func expectRemote(_ request: Task<Void, any Error>, _ event: String, _ reply: String) async throws {
            try await requester.forward(event, 1, to: responder)
            try await responder.forward(reply, 1, to: requester)
            do {
                try await request.value
                Issue.record("\(event) succeeded")
            } catch RuntimeRequestError.replyFailed(let failure, _) {
                #expect(failure == .remote(code: 503, message: "busy \"now\""), "\(event)")
            }
        }
        try await expectRemote(
            Task { _ = try await runtime.first(sensors.discovery(), deadline: soon()) }, "DSC", "RSV"
        )
        try await expectRemote(
            Task { _ = try await runtime.first(sensors.query(), deadline: soon()) }, "QRY", "RTV"
        )
        try await expectRemote(
            Task { _ = try await runtime.first(sensors.update(Sensor(id: id)), deadline: soon()) }, "UPD", "CPL"
        )
        await requester.runtime.close()
        await responder.runtime.close()
    }

    @Test("only a complete error pair without a result is a remote failure", arguments: typedProfiles)
    func objectRemoteErrorRule(profile: WireProfile) async throws {
        let node = try await TypedNode(requesterID, profile: profile)
        let runtime = node.runtime
        let sensors = try sensorContract()
        let id = try uuid(sensorID)
        let code = profile == .coaty3JSON ? Array("7".utf8) : cborHead(0, 7)
        let message = text("no", profile)
        let partial = [wrapped("code", code, profile), wrapped("message", message, profile)]
        let full = pair(("code", code), ("message", message), profile)
        let none = cborOrJSONArray([], profile)

        // A normal empty Retrieve, and private data with one field only.
        let queried = Task { try await runtime.collect(sensors.query(), limit: 3, deadline: soon()) }
        let query = try await node.published("QRY")[0]
        try await node.reply(to: query, payload: wrapped("objects", none, profile), event: "RTV")
        for data in partial {
            try await node.reply(to: query, payload: pair(("objects", none), ("privateData", data), profile), event: "RTV")
        }
        #expect(try await queried.value.replies.map { try $0.get() } == [[], [], []])

        // A normal nil Complete, partial private data, and an `error` member.
        let cases: [([UInt8], RuntimeTypedEventFailure?)] = [
            (emptyObject(profile), nil),
            (wrapped("privateData", partial[0], profile), nil),
            (wrapped("privateData", partial[1], profile), nil),
            (wrapped("privateData", full, profile), .remote(code: 7, message: "no")),
            (wrapped("error", full, profile), .remote(code: 7, message: "no")),
        ]
        for (index, entry) in cases.enumerated() {
            let update = Task { try await runtime.first(sensors.update(Sensor(id: id)), deadline: soon()).value }
            let request = try await node.published("UPD", count: 2 * index + 1)[2 * index]
            try await node.reply(to: request, payload: entry.0, event: "CPL")
            do {
                #expect(try await update.value == nil)
                #expect(entry.1 == nil, "case \(index)")
            } catch RuntimeRequestError.replyFailed(let failure, _) {
                #expect(failure == entry.1, "case \(index)")
            }
        }
        await runtime.close()
    }

    @Test("discovery and query escape the object type", arguments: typedProfiles)
    func objectTypeEscaping(profile: WireProfile) async throws {
        let node = try await TypedNode(requesterID, profile: profile)
        let runtime = node.runtime
        // The type, and its JSON string content.
        let types = [(#"com.example.Q"uote"#, #"com.example.Q\"uote"#),
                     (#"com.example.Back\slash"#, #"com.example.Back\\slash"#),
                     ("com.example.Thermomètre", "com.example.Thermomètre")]
        for (index, (type, escaped)) in types.enumerated() {
            let contract = try RuntimeObjectContract(objectType: type, object: typedSensorCodec)
            let item = profile == .coaty3JSON ? Array("\"\(escaped)\"".utf8) : cborText(type)
            let expected = wrapped("objectTypes", cborOrJSONArray([item], profile), profile)
            for (event, request) in [("DSC", true), ("QRY", false)] {
                let call = Task {
                    if request {
                        _ = try await runtime.collect(contract.discovery(), limit: 1, deadline: soon())
                    } else {
                        _ = try await runtime.collect(contract.query(), limit: 1, deadline: soon())
                    }
                }
                let published = try await node.published(event, count: index + 1)
                #expect(published.last?.payload == expected, "\(event) \(type)")
                call.cancel()
                _ = try? await call.value
            }
        }
        await runtime.close()
    }

    @Test("an object over the field limit is reported as such", arguments: typedProfiles)
    func objectFieldLimitReason(profile: WireProfile) async throws {
        let node = try await TypedNode(requesterID, profile: profile)
        let runtime = node.runtime
        let sensors = try sensorContract()
        let id = try uuid(sensorID)
        let keys = (10..<35).map { "k\($0)" }
        let zero = profile == .coaty3JSON ? Array("0".utf8) : cborHead(0, 0)
        let large = profile == .coaty3JSON
            ? Array("{".utf8) + Array(keys.map { "\"\($0)\":0" }.joined(separator: ",").utf8) + Array("}".utf8)
            : cborMap(keys.map { ($0, zero) })

        let completed = Task { try await runtime.first(sensors.update(Sensor(id: id)), deadline: soon()) }
        let update = try await node.published("UPD")[0]
        try await node.reply(to: update, payload: wrapped("object", large, profile), event: "CPL")
        do {
            _ = try await completed.value
            Issue.record("expected a failure")
        } catch RuntimeRequestError.replyFailed(.undecodable(let reason), _) {
            #expect(reason.contains("24 top-level fields"))
        }
        // The processor refuses such an Advertise before an observer sees it.
        let receipt = await runtime.receive(.profile(
            route: "\(profile == .coaty3JSON ? "coaty/3" : "axoloty/1")/test/ADV:CoatyObject/\(responderID)",
            payload: wrapped("object", large, profile), nowMS: monotonicNowMS()
        ))
        #expect(receipt != .accepted)
        await runtime.close()
    }

    // MARK: - Object observation

    @Test("a repeated advertisement is rejected locally until a Deadvertise", arguments: typedProfiles)
    func objectLocalRepeat(profile: WireProfile) async throws {
        let node = try await TypedNode(requesterID, profile: profile)
        let sensors = try sensorContract()
        let publication = sensors.advertisement(Sensor(id: try uuid(sensorID)))
        try await node.runtime.publish(publication)
        let duplicate = RuntimeAdmissionError(receipt: .rejected(.protocol(.duplicate)))
        await #expect(throws: RuntimePublicationError.notAdmitted(duplicate)) {
            try await node.runtime.publish(publication)
        }
        let ids = profile == .coaty3JSON
            ? Array(#"{"objectIds":["\#(sensorID)"]}"#.utf8)
            : cborMap([("objectIds", cborHead(4, 1) + [0xD8, 0x25, 0x50]
                + withUnsafeBytes(of: try uuid(sensorID).bytes) { Array($0) })])
        #expect(await node.runtime.publish(.deadvertise(ids)) == .accepted)
        try await node.runtime.publish(publication)
        await node.runtime.close()
    }

    @Test("a peer's repeated advertisement reaches coaty/3 observers only", arguments: typedProfiles)
    func objectPeerRepeat(profile: WireProfile) async throws {
        let sensors = try sensorContract()
        let first = try uuid(sensorID)
        let sentinel = try uuid(sentinelSensorID)
        let node = try await TypedNode(requesterID, profile: profile)
        try await node.runtime.observe(sensors, overflow: .lossSensitive(capacity: 8)) { events in
            await node.advertise(sensorID, type: sensorType, profile: profile)
            await node.advertise(sensorID, type: sensorType, profile: profile)
            await node.advertise(sentinelSensorID, type: sensorType, profile: profile)
            var iterator = events.makeAsyncIterator()
            var received: [UUID16] = []
            while received.last != sentinel, let event = await iterator.next() {
                received.append(try event.get().id)
            }
            #expect(received == (profile == .coaty3JSON ? [first, first, sentinel] : [first, sentinel]))
        }
        await node.runtime.close()
    }

    @Test("a core object type can be observed", arguments: typedProfiles)
    func coreObjectTypeObservation(profile: WireProfile) async throws {
        let codec = RuntimeValueCodec<Sensor>.object(
            encode: { sensor, writer in
                try writer.beginObject()
                try writeString(&writer, "coreType", "Task")
                try writer.writeComma()
                try writeString(&writer, "name", "probe")
                try writer.writeComma()
                try writer.writeUUIDField("objectId", sensor.id)
                try writer.writeComma()
                try writeString(&writer, "objectType", "coaty.Task")
                try writer.endObject()
            },
            decode: { reader, _ in
                guard let id = reader.readUUID("objectId") else { throw CodecFailure() }
                return Sensor(id: id)
            }
        )
        let tasks = try RuntimeObjectContract(objectType: "coaty.Task", object: codec)
        let id = try uuid(sensorID)
        let publisher = try await TypedNode(responderID, profile: profile)
        let subscriber = try await TypedNode(requesterID, profile: profile)
        try await publisher.runtime.publish(tasks.advertisement(Sensor(id: id)))
        let frame = try await publisher.published("ADV")[0]
        #expect(frame.route.contains("/ADV:Task/"))
        try await subscriber.runtime.observe(tasks, overflow: .lossy(capacity: 4)) { events in
            #expect(await subscriber.receive(frame) == .accepted)
            var iterator = events.makeAsyncIterator()
            let observed = try #require(await iterator.next()).get()
            #expect(observed == Sensor(id: id))
        }
        await publisher.runtime.close()
        await subscriber.runtime.close()
    }

    @Test("a typed observation receives each publication once and no other type", arguments: typedProfiles)
    func objectObservation(profile: WireProfile) async throws {
        let sensors = try sensorContract()
        let others = try RuntimeObjectContract(
            objectType: "com.example.Other", object: sensorCodec(type: "com.example.Other")
        )
        let publisher = try await TypedNode(responderID, profile: profile)
        let subscriber = try await TypedNode(requesterID, profile: profile)
        let first = try uuid(sensorID)
        let second = try uuid(otherSensorID)
        try await publisher.runtime.publish(others.advertisement(Sensor(id: try uuid(thirdSensorID))))
        try await publisher.runtime.publish(sensors.advertisement(Sensor(id: first)))
        try await publisher.runtime.publish(sensors.advertisement(Sensor(id: second)))
        let frames = try await publisher.published("ADV", count: 6)

        let received = try await subscriber.runtime.observe(sensors, overflow: .lossSensitive(capacity: 8)) { events in
            // Admission is synchronous, so every frame is processed on return.
            var receipts: [RuntimeReceipt] = []
            for frame in frames { receipts.append(await subscriber.receive(frame)) }
            // Each publication has two routes, and only the first one delivers.
            #expect(receipts.filter { $0 == .accepted }.count == 3)
            // A later object marks the end: a duplicate would come before it.
            await subscriber.advertise(sentinelSensorID, type: sensorType, profile: profile)
            let sentinel = try uuid(sentinelSensorID)
            var iterator = events.makeAsyncIterator()
            var received: [Sensor] = []
            while received.last?.id != sentinel, let event = await iterator.next() {
                #expect(event.context.provenance == .transport)
                received.append(try event.get())
            }
            return received
        }
        #expect(received == [Sensor(id: first), Sensor(id: second), Sensor(id: try uuid(sentinelSensorID))])
        #expect(await subscriber.runtime.scopeSnapshotForTesting().scopeIDs.isEmpty)
        await publisher.runtime.close()
        await subscriber.runtime.close()
    }

    @Test("an undecodable Advertise is delivered as a failure and the stream continues", arguments: typedProfiles)
    func objectObservationFailure(profile: WireProfile) async throws {
        let strict = try RuntimeObjectContract(
            objectType: sensorType,
            object: RuntimeValueCodec<Sensor>.object(
                encode: typedSensorCodec.encodeValue,
                decode: { reader, _ in
                    guard let id = reader.readUUID("objectId"), id != (try uuid(sensorID)) else {
                        throw CodecFailure()
                    }
                    return Sensor(id: id)
                }
            )
        )
        let node = try await TypedNode(requesterID, profile: profile)
        try await node.runtime.observe(strict, overflow: .lossy(capacity: 4)) { events in
            await node.advertise(sensorID, type: sensorType, profile: profile)
            await node.advertise(otherSensorID, type: sensorType, profile: profile)
            var iterator = events.makeAsyncIterator()
            let refused = try #require(await iterator.next())
            let accepted = try #require(await iterator.next())
            #expect(failureReason(refused) != nil)
            #expect(try accepted.get() == Sensor(id: try uuid(otherSensorID)))
        }
        await node.runtime.close()
    }

    @Test("an object above the typed field limit is an explicit failure", arguments: typedProfiles)
    func objectObservationFieldLimit(profile: WireProfile) async throws {
        let extra = (10..<31).map { "p\($0)" }
        var object = sensorObject(sensorID, sensorType, profile)
        if profile == .coaty3JSON {
            object.removeLast()
            object += Array(extra.map { ",\"\($0)\":0" }.joined().utf8) + Array("}".utf8)
        } else {
            object.replaceSubrange(0..<1, with: cborHead(5, 25))
            object += extra.flatMap { cborText($0) + [0] }
        }
        let prefix = profile == .coaty3JSON ? "coaty/3" : "axoloty/1"
        let node = try await TypedNode(requesterID, profile: profile)
        try await node.runtime.observe(try sensorContract(), overflow: .lossy(capacity: 4)) { events in
            await node.receive(
                "\(prefix)/test/ADV:CoatyObject/\(responderID)", wrapped("object", object, profile)
            )
            var iterator = events.makeAsyncIterator()
            let refused = try #require(await iterator.next())
            #expect(failureReason(refused)?.contains("at most 24 top-level fields") == true)
        }
        await node.runtime.close()
    }

    @Test("a typed observation survives a reconnect and ends on overflow", arguments: typedProfiles)
    func objectObservationScope(profile: WireProfile) async throws {
        let sensors = try sensorContract()
        let node = try await TypedNode(requesterID, profile: profile)
        let runtime = node.runtime
        try await runtime.observe(sensors, overflow: .latestValue) { events in
            await runtime.reconnect()
            await node.advertise(sensorID, type: sensorType, profile: profile)
            var iterator = events.makeAsyncIterator()
            let value = try #require(await iterator.next()).get()
            let expected = try uuid(sensorID)
            #expect(value == Sensor(id: expected))
        }
        await #expect(throws: RuntimeObservationError.overflowed(capacity: 1)) {
            try await runtime.observe(sensors, overflow: .lossSensitive(capacity: 1)) { _ in
                await node.advertise(otherSensorID, type: sensorType, profile: profile)
                await node.advertise(thirdSensorID, type: sensorType, profile: profile)
            }
        }
        await runtime.close()
        await #expect(throws: RuntimeObservationError.self) {
            try await runtime.observe(sensors, overflow: .latestValue) { _ in }
        }
    }

    @Test("the documented end-to-end example runs", arguments: typedProfiles)
    func documentedExample(profile: WireProfile) async throws {
        let sensors = try sensorContract()
        let id = try uuid(sensorID)
        let transport = TestTransport(wireProfile: profile)
        let builder = try RuntimeBuilder(sourceID: try uuid(requesterID), namespace: "test")
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        let run = Task {
            try await announceAndDiscover(runtime, thermometers: sensors, sensor: Sensor(id: id), deadline: soon())
        }
        try await waitUntil("published Discover") {
            await transport.publications().contains { routeEventType($0.route) == "DSC" }
        }
        let request = try #require(await transport.publications().first { routeEventType($0.route) == "DSC" })
        let namespace = request.route.split(separator: "/").prefix(3).joined(separator: "/")
        let correlation = request.route.split(separator: "/").last ?? ""
        _ = await runtime.receive(.profile(
            route: "\(namespace)/RSV/\(responderID)/\(correlation)",
            payload: wrapped("object", sensorObject(sensorID, sensorType, profile), profile),
            nowMS: monotonicNowMS()
        ))
        #expect(try await run.value == [Sensor(id: id)])
    }

    // MARK: - Own events

    @Test("typed observations skip the runtime's own events unless asked", arguments: typedProfiles)
    func observationSources(profile: WireProfile) async throws {
        let sensors = try sensorContract()
        let own = Sensor(id: try uuid(sensorID))
        let peer = Sensor(id: try uuid(otherSensorID))
        let node = try await TypedNode(requesterID, profile: profile)
        let runtime = node.runtime
        try await runtime.observe(sensors, from: .all, overflow: .lossy(capacity: 8)) { all in
            // One slot: an own event that used it would end this observation.
            try await runtime.observe(sensors, overflow: .lossSensitive(capacity: 1)) { peers in
                try await runtime.publish(sensors.advertisement(own))
                await node.advertise(otherSensorID, type: sensorType, profile: profile)
                var fromPeers = peers.makeAsyncIterator()
                #expect(try await fromPeers.next()?.get() == peer)
            }
            var fromAll = all.makeAsyncIterator()
            #expect(try await fromAll.next()?.get() == own)
            #expect(try await fromAll.next()?.get() == peer)
        }
        await runtime.close()
    }

    @Test("the raw observation delivers own events unless asked not to")
    func rawObservationSources() async throws {
        let node = try await TypedNode(requesterID, profile: .coaty3JSON)
        let runtime = node.runtime
        let channel = RuntimeEventSelector.channel(identifier: "c")
        let route = "coaty/3/test/CHN:c/"
        try await runtime.observe(channel, overflow: .lossy(capacity: 8)) { all in
            try await runtime.observe(channel, from: .peers, overflow: .lossSensitive(capacity: 1)) { peers in
                #expect(await runtime.publish(.channel(identifier: "c", payload: Array("{}".utf8))) == .accepted)
                // The echo of a broker carries the runtime's own source.
                await node.receive(route + requesterID, Array("{}".utf8))
                await node.receive(route + responderID, Array("{}".utf8))
                var fromPeers = peers.makeAsyncIterator()
                let responder = try uuid(responderID)
                #expect(await fromPeers.next()?.context.sourceID == responder)
            }
            var fromAll = all.makeAsyncIterator()
            let requester = try uuid(requesterID)
            #expect(await fromAll.next()?.context.provenance == .local)
            #expect(await fromAll.next()?.context.sourceID == requester)
        }
        await runtime.close()
    }

    // MARK: - Departures

    @Test("a withdrawal and a graceful stop are departures", arguments: typedProfiles)
    func departures(profile: WireProfile) async throws {
        let sensors = try sensorContract()
        let id = try uuid(sensorID)
        let peerID = try uuid(responderID)
        let peer = try await TypedNode(responderID, profile: profile, hasIdentity: true)
        let observer = try await TypedNode(requesterID, profile: profile)
        try await peer.runtime.publish(sensors.advertisement(Sensor(id: id)))
        try await peer.runtime.publish(sensors.deadvertisement(objectID: id))
        await peer.runtime.stop()
        let frames = try await peer.published("DAD", count: 2)
        try #require(frames.count == 2)

        try await observer.runtime.observeDepartures(overflow: .lossSensitive(capacity: 4)) { events in
            for frame in frames { #expect(await observer.receive(frame) == .accepted) }
            var iterator = events.makeAsyncIterator()
            let withdrawal = try #require(await iterator.next())
            #expect(withdrawal.context.sourceID == peerID)
            #expect(withdrawal.context.provenance == .transport)
            #expect(try withdrawal.get().objectIDs == [id])
            let stop = try #require(await iterator.next())
            #expect(stop.context.sourceID == peerID)
            #expect(try stop.get().objectIDs == [peerID])
        }
        await peer.runtime.close()
        await observer.runtime.close()
    }

    @Test("a departure has every identifier that is a UUID", arguments: typedProfiles)
    func departureIdentifiers(profile: WireProfile) async throws {
        let node = try await TypedNode(requesterID, profile: profile)
        let runtime = node.runtime
        let first = try uuid(sensorID)
        let second = try uuid(otherSensorID)
        let route = "\(profile == .coaty3JSON ? "coaty/3" : "axoloty/1")/test/DAD/\(responderID)"
        func payload(_ identifiers: [String]) -> [UInt8] {
            wrapped("objectIds", textArray(identifiers, profile), profile)
        }
        let several = try RuntimeWirePayload.deadvertise(uuid: first, additionalIDs: [second], profile: profile)
        // An identifier alone is not a list, and an empty string is not an identifier.
        let malformed = [wrapped("objectIds", text(sensorID, profile), profile), payload([sensorID, ""])]
        let valid: [([UInt8], [UUID16])] = [
            (several, [first, second]),
            (payload([sensorID, "not-a-uuid", otherSensorID]), [first, second]),
            (payload(["not-a-uuid"]), []),
            (payload([]), []),
        ]
        try await runtime.observeDepartures(overflow: .lossSensitive(capacity: 8)) { events in
            for bytes in malformed {
                #expect(await runtime.receive(.profile(route: route, payload: bytes, nowMS: monotonicNowMS())) != .accepted)
            }
            var iterator = events.makeAsyncIterator()
            for (bytes, expected) in valid {
                #expect(await runtime.receive(.profile(route: route, payload: bytes, nowMS: monotonicNowMS())) == .accepted)
                let event = try #require(await iterator.next())
                #expect(try event.get().objectIDs == expected)
            }
        }
        await runtime.close()
    }

    @Test("departures leave out the runtime's own withdrawals unless asked", arguments: typedProfiles)
    func departureSources(profile: WireProfile) async throws {
        let sensors = try sensorContract()
        let own = try uuid(sensorID)
        let peerID = try uuid(responderID)
        let node = try await TypedNode(requesterID, profile: profile)
        let runtime = node.runtime
        let route = "\(profile == .coaty3JSON ? "coaty/3" : "axoloty/1")/test/DAD/\(responderID)"
        let peerLeft = try RuntimeWirePayload.deadvertise(uuid: peerID, profile: profile)
        try await runtime.publish(sensors.advertisement(Sensor(id: own)))
        try await runtime.observeDepartures(from: .all, overflow: .lossy(capacity: 8)) { all in
            // One slot: an own event that used it would end this observation.
            try await runtime.observeDepartures(overflow: .lossSensitive(capacity: 1)) { peers in
                try await runtime.publish(sensors.deadvertisement(objectID: own))
                await node.receive(route, peerLeft)
                var fromPeers = peers.makeAsyncIterator()
                #expect(try await fromPeers.next()?.get().objectIDs == [peerID])
            }
            var fromAll = all.makeAsyncIterator()
            let local = try #require(await fromAll.next())
            #expect(local.context.provenance == .local)
            #expect(try local.get().objectIDs == [own])
            #expect(try await fromAll.next()?.get().objectIDs == [peerID])
        }
        await runtime.close()
    }

    // MARK: - Channel observation

    @Test("a typed Channel observation exposes the object and private data", arguments: typedProfiles)
    func channelObservation(profile: WireProfile) async throws {
        let channel = try RuntimeChannelContract(
            identifier: "temperature", object: typedSensorCodec, privateData: typedReadingCodec
        )
        let bare = try RuntimeChannelContract(identifier: "temperature", object: typedSensorCodec)
        let publisher = try await TypedNode(responderID, profile: profile)
        let subscriber = try await TypedNode(requesterID, profile: profile)
        let id = try uuid(sensorID)
        try await publisher.runtime.publish(channel.publication(Sensor(id: id), privateData: Reading(celsius: 22)))
        try await publisher.runtime.publish(channel.publication(Sensor(id: id)))
        let frames = try await publisher.published("CHN", count: 2)
        let route = frames[0].route
        let object = sensorObject(sensorID, sensorType, profile)
        let reading = wrapped("celsius", profile == .coaty3JSON ? Array("22".utf8) : cborHead(0, 22), profile)
        let raw: [[UInt8]] = [
            wrapped("objects", cborOrJSONArray([object], profile), profile),
            wrapped("privateData", reading, profile),
            pair(("object", object), ("privateData", emptyObject(profile)), profile),
        ]

        try await subscriber.runtime.observe(channel, overflow: .lossSensitive(capacity: 8)) { events in
            for frame in frames { _ = await subscriber.receive(frame) }
            for payload in raw { await subscriber.receive(route, payload) }
            var iterator = events.makeAsyncIterator()
            let full = try #require(await iterator.next()).get()
            #expect(full.object == Sensor(id: id))
            #expect(full.privateData == Reading(celsius: 22))
            let plain = try #require(await iterator.next()).get()
            #expect(plain.object == Sensor(id: id))
            #expect(plain.privateData == nil)
            let several = try #require(await iterator.next())
            #expect(failureReason(several)?.contains("several objects") == true)
            let dataOnly = try #require(await iterator.next())
            #expect(failureReason(dataOnly)?.contains("without an object") == true)
            let refused = try #require(await iterator.next())
            #expect(failureReason(refused) != nil)
            // An external producer sends the object without an envelope.
            await subscriber.receive(route, object)
            let unwrapped = try #require(await iterator.next()).get()
            #expect(unwrapped.object == Sensor(id: id))
            #expect(unwrapped.privateData == nil)
        }
        // A contract without private data ignores what the event carries.
        try await subscriber.runtime.observe(bare, overflow: .latestValue) { events in
            _ = await subscriber.receive(frames[0])
            var iterator = events.makeAsyncIterator()
            let value = try #require(await iterator.next()).get()
            #expect(value.object == Sensor(id: id))
            #expect(value.privateData == nil)
        }
        await publisher.runtime.close()
        await subscriber.runtime.close()
    }
}
