// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
@_spi(AxolotyExperimental) import AxolotyProtocol
import AxolotyStaticRuntime
@_spi(AxolotyExperimental) import AxolotyWire
import Testing

/// P1–P5. The host and static responder receive identical envelopes. Each
/// envelope here passes raw admission, independently of its answer count.
struct DiscoverProbe {
    static let name = "axoloty.sensor.Node"
    let value: ResponderValue
    let decision: ProtocolDiscoverMatch

    init(_ list: ResponderValue, _ decision: ProtocolDiscoverMatch) {
        self.init(fields: [("objectTypes", list)], decision)
    }

    init(fields: [(String, ResponderValue)], _ decision: ProtocolDiscoverMatch) {
        self.value = .object(fields)
        self.decision = decision
    }

    static func common(_ profile: WireProfile) -> [Self] {
        let hit = ResponderValue.types(name)
        var probes: [Self] = [
            Self(hit, .match),
            Self(.types(name + "Extra"), .noMatch),
            Self(.array([.text(name), .number(42)]), .invalidList),
            Self(.types("other", name, name), .match),
            Self(.types(), .noMatch),
            Self(.types("axoloty.sensor.Nod", name.lowercased(), "x" + name + "x"), .noMatch),
            Self(.array([hit]), .invalidList),
            Self(fields: [], .unsupportedSelector),
            Self(.null, .unsupportedSelector),
            Self(fields: [("coreTypes", .types("CoatyObject"))], .unsupportedSelector),
            Self(fields: [("externalId", .text("x")), ("objectTypes", hit)], .unsupportedSelector),
            Self(fields: [("coreTypes", .types("CoatyObject")), ("objectTypes", hit)], .unsupportedSelector),
            Self(fields: [("objectId", .null), ("objectTypes", hit)], .match),
            Self(fields: [("extra", .text("preserved")), ("objectTypes", hit)], .match),
        ]
        if profile == .coaty3JSON {
            probes.append(Self(.types(#"axoloty.sensor.\u004eode"#), .match))
        } else {
            probes.append(Self(.types(#"axoloty.sensor.\u004eode"#), .noMatch))
            let long = name + String(repeating: "x", count: 475 - name.utf8.count)
            probes.append(Self(.types(long), .noMatch))
            probes.append(Self(.types(name, long), .match))
        }
        return probes
    }
}

struct DiscoverMatchingProtocolTraceTests {
    private static let peer = "00000000-0000-4000-8000-00000000000a"
    private static let objectID = "00000000-0000-4000-8000-0000000000c1"
    private static let type: StaticString = "axoloty.sensor.Node"

    @Test(arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func staticResponder(profile: WireProfile) throws {
        let codec = WireCodec(profile: profile, maximumPayloadBytes: 512)
        var runtime = try StaticRuntime<2, 512>(registryID: ObjectID(uuid: .zero), wireCodec: codec)
        let object = ResponderValue.object([("object", .object([
            ("name", .text("probe")), ("coreType", .text("CoatyObject")),
            ("objectId", .text(Self.objectID)), ("objectType", .text(DiscoverProbe.name)),
        ]))]).bytes(profile)
        var probes = DiscoverProbe.common(profile)
        // The host's existing ID responders are wider offers.
        let id = ResponderValue.text(Self.peer)
        probes.append(DiscoverProbe(fields: [("objectId", id)], .unsupportedSelector))
        probes.append(DiscoverProbe(fields: [
            ("objectId", id), ("objectTypes", .types(DiscoverProbe.name)),
        ], .unsupportedSelector))
        for round in 0...1 {
            if round == 1 {
                let outcome = object.withUnsafeBufferPointer { bytes in
                    runtime.send(.advertise(sourceID: .zero, payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)))
                }
                #expect(outcome == .accepted)
                runtime.drain { _ in }
            }
            for (index, probe) in probes.enumerated() {
                let payload = probe.value.bytes(profile)
                let number = round * probes.count + index
                #expect(receive(&runtime, codec, payload, number) == .accepted)
                let result = drain(&runtime, codec, payload)
                #expect(result.decision == probe.decision, "\(probe.value)")
                if probe.decision == .match {
                    let correlation = try #require(result.correlation)
                    #expect(correlation == UUID16(parsing: correlationText(number)))
                    let outcome = object.withUnsafeBufferPointer { bytes in
                        runtime.send(.resolve(
                            sourceID: .zero, correlationID: correlation,
                            payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
                        ))
                    }
                    #expect(outcome == .accepted)
                }
                #expect(runtime.actionCount == (probe.decision == .match ? 1 : 0))
                runtime.drain { action in
                    guard case .publish(let reply) = action else {
                        Issue.record("Expected Resolve")
                        return
                    }
                    #expect(reply.routingKey.capability == .resolve)
                    #expect(reply.routingKey.sourceID == .zero)
                    #expect(reply.routingKey.correlationID == result.correlation)
                    #expect(reply.payload.ownedBytes() == object)
                }
            }
        }
    }

    private func correlationText(_ number: Int) -> String {
        "00000000-0000-4000-8000-0000000001\(10 + number)"
    }

    private func receive<let bound: Int>(
        _ runtime: inout StaticRuntime<2, bound>, _ codec: WireCodec, _ payload: [UInt8], _ number: Int
    ) -> ProtocolProcessOutcome {
        let prefix = codec.profile == .coaty3JSON ? "coaty/3" : "axoloty/1"
        let route = "\(prefix)/axoloty-embedded/DSC/\(Self.peer)/\(correlationText(number))"
        return Array(route.utf8).withUnsafeBufferPointer { topic in
            payload.withUnsafeBufferPointer { bytes in
                runtime.receive(
                    topic: ByteSlice(bytes: topic.baseAddress!, length: topic.count),
                    payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count), nowMS: 0
                )
            }
        }
    }

    private func drain<let bound: Int>(
        _ runtime: inout StaticRuntime<2, bound>, _ codec: WireCodec, _ payload: [UInt8]
    ) -> (decision: ProtocolDiscoverMatch?, correlation: UUID16?) {
        #expect(runtime.actionCount == 1)
        var decision: ProtocolDiscoverMatch?
        var correlation: UUID16?
        runtime.drain { action in
            guard case .deliver(let event) = action else {
                Issue.record("Missing Discover delivery")
                return
            }
            #expect(event.payload.ownedBytes() == payload)
            correlation = event.routingKey.correlationID
            decision = event.payload.withBytes { pointer, length in
                let reader = codec.reader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: length)
                return try? ProtocolDiscoverMatch.evaluate(reader, objectType: Self.type)
            }
        }
        return (decision, correlation)
    }

    @Test("B1 counts frame bytes separately from the 512-name limit")
    func constrainedBoundary() throws {
        let codec = WireCodec(profile: .axoloty1CBOR, maximumPayloadBytes: 512)
        var runtime = try StaticRuntime<2, 512>(registryID: ObjectID(uuid: .zero), wireCodec: codec)
        let name = DiscoverProbe.name
        for (number, size) in [34, 512, 513, 34].enumerated() {
            let types: ResponderValue = size == 34 ? .types(name) : .types(name, String(repeating: "x", count: size - 37))
            let payload = ResponderValue.object([("objectTypes", types)]).bytes(codec.profile)
            #expect(payload.count == size)
            let result = receive(&runtime, codec, payload, number)
            if size > 512 {
                #expect(result == .rejected(.capacityExceeded))
                #expect(runtime.actionCount == 0)
            } else {
                #expect(result == .accepted)
                #expect(drain(&runtime, codec, payload).decision == .match)
            }
        }
    }

    @Test(arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func memberBoundary(profile: WireProfile) throws {
        let codec = WireCodec(profile: profile, maximumPayloadBytes: 2_048)
        var runtime = try StaticRuntime<2, 2_048>(registryID: ObjectID(uuid: .zero), wireCodec: codec)
        for count in [512, 513] {
            let other = profile == .coaty3JSON ? "" : "x"
            let names = [ResponderValue.text(DiscoverProbe.name)] + Array(repeating: .text(other), count: count - 1)
            let payload = ResponderValue.object([("objectTypes", .array(names))]).bytes(profile)
            #expect(payload.count < 2_048)
            #expect(receive(&runtime, codec, payload, count - 512) == .accepted)
            let result = drain(&runtime, codec, payload)
            #expect(result.decision == (count == 512 ? .match : .invalidList))
        }
    }

    @Test(arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func malformedEnvelope(profile: WireProfile) throws {
        let codec = WireCodec(profile: profile, maximumPayloadBytes: 512)
        var runtime = try StaticRuntime<2, 512>(registryID: ObjectID(uuid: .zero), wireCodec: codec)
        let scalar = ResponderValue.object([("objectTypes", .text("x"))]).bytes(profile)
        let valid = ResponderValue.object([("objectTypes", .types("x"))]).bytes(profile)
        var invalid = valid
        invalid[try #require(valid.lastIndex(of: UInt8(ascii: "x")))] = 0xFF
        for (index, payload) in [scalar, invalid, Array(valid.dropLast())].enumerated() {
            #expect(receive(&runtime, codec, payload, index) == .rejected(.malformedPayload))
            #expect(runtime.actionCount == 0)
        }
    }

    @Test("Escaped JSON is compared by decoded bytes without normalization")
    func escapedNames() throws {
        let codec = WireCodec(profile: .coaty3JSON)
        let json = #" { "objectTypes" : [ "wrong,\"value", "\u00e9\ud83d\ude00\\x" ] } "#
        try Array(json.utf8).withUnsafeBufferPointer { bytes in
            let reader = codec.reader(bytes: bytes.baseAddress!, length: bytes.count)
            let exact = try ProtocolDiscoverMatch.evaluate(reader, objectType: "é😀\\x")
            let different = try ProtocolDiscoverMatch.evaluate(reader, objectType: "e\u{301}😀\\x")
            #expect(exact == .match)
            #expect(different == .noMatch)
        }
    }

    @Test("The binding writes one Discover interest or leaves the buffer alone")
    func bindingInterest() throws {
        let routes: [(TopicBuilder.DiscoverBinding, String)] = [
            (.coaty3MQTT, "coaty/3/axoloty-embedded/DSC/+/+"),
            (.axoloty1Zenoh, "axoloty/1/axoloty-embedded/DSC/*/*"),
        ]
        for (binding, route) in routes {
            var storage = Array(repeating: UInt8(0), count: route.utf8.count)
            try storage.withUnsafeMutableBufferPointer { buffer in
                var short = TopicBuilder(buffer: buffer.baseAddress!, capacity: buffer.count - 1)
                #expect(throws: WireEncodeError.bufferOverflow) {
                    try short.writeDiscoverInterest(for: binding, namespace: "axoloty-embedded")
                }
                var builder = TopicBuilder(buffer: buffer.baseAddress!, capacity: buffer.count)
                for name: StaticString in ["", "a/b", "#", "+"] {
                    #expect(throws: WireEncodeError.invalidValue) {
                        try builder.writeDiscoverInterest(for: binding, namespace: name)
                    }
                }
                #expect(throws: WireEncodeError.invalidValue) {
                    try builder.writeDiscoverInterest(for: .axoloty1Zenoh, namespace: "*")
                }
                #expect(buffer.allSatisfy { $0 == 0 })
                try builder.writeDiscoverInterest(for: binding, namespace: "axoloty-embedded")
                #expect(builder.position == buffer.count)
            }
            #expect(storage == Array(route.utf8))
        }
    }
}
