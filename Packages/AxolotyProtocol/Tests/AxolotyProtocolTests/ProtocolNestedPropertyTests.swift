// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
@testable import AxolotyProtocol
import AxolotyWire

private let profiles: [WireProfile] = [.coaty3JSON, .axoloty1CBOR]

/// The limit of 24 keys applies to the root of a message, not to its object.
@Suite("Nested property count")
struct ProtocolNestedPropertyTests {
    private static let source = "00000000-0000-4000-8000-000000000501"
    private static let objectID = "00000000-0000-4000-8000-000000000502"

    @Test("an inbound object can have any number of properties", arguments: [24, 25, 100], profiles)
    func inbound(count: Int, profile: WireProfile) throws {
        let payload = Self.payload(count, profile: profile)
        var processor = ProtocolProcessor<2>(wireCodec: WireCodec(profile: profile))
        #expect(try Self.receive("ADV:IoSource", payload, profile, into: &processor) == .accepted)
        #expect(processor.state.activeObjects == 1)
        #expect(try Self.receive("CHN:fixture", payload, profile, into: &processor) == .accepted)
    }

    @Test("an inbound Advertise with a repeated property is malformed", arguments: [23, 24, 25, 99], profiles)
    func inboundRepeatedProperty(count: Int, profile: WireProfile) throws {
        for repeated in ["p0", "p\(count - 4)", "objectId"] {
            let payload = Self.payload(count, repeating: repeated, profile: profile)
            var processor = ProtocolProcessor<2>(wireCodec: WireCodec(profile: profile))
            #expect(try Self.receive("ADV:IoSource", payload, profile, into: &processor) == .rejected(.malformedPayload))
            #expect(processor.state.activeObjects == 0)
        }
    }

    @Test("presence accepts any number of properties", arguments: [24, 25, 100])
    func presence(count: Int) throws {
        let payload = Self.payload(count, profile: .axoloty1CBOR)
        var processor = try ProtocolProcessor<2>(
            wireCodec: WireCodec(profile: .axoloty1CBOR), presencePolicy: .enabled
        )
        #expect(try Self.receive("ADV:IoSource", payload, .axoloty1CBOR, into: &processor) == .accepted)
        #expect(processor.state.activeObjects == 1)
    }

    @Test("an outbound object can have any number of properties", arguments: [24, 25, 100], profiles)
    func outbound(count: Int, profile: WireProfile) throws {
        let source = try #require(UUID16(parsing: Self.source))
        let correlation = try #require(UUID16(parsing: Self.objectID))
        Self.payload(count, profile: profile).withUnsafeBufferPointer { buffer in
            let payload = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            var processor = ProtocolProcessor<4>(wireCodec: WireCodec(profile: profile))
            for operation in [
                ProtocolLocalOperation.advertise(sourceID: source, payload: payload),
                .update(sourceID: source, correlationID: correlation, payload: payload, requestTimeoutMS: nil),
            ] {
                var sink = InlineProtocolActionSink<4>()
                #expect(processor.processOutbound(operation, sink: &sink) == .accepted)
                // One publication for the core type and one for the object type.
                #expect(sink.count == 2)
            }
        }
    }

    @Test("an outbound object with a repeated property is refused", arguments: [23, 24, 25, 99], profiles)
    func outboundRepeatedProperty(count: Int, profile: WireProfile) throws {
        let source = try #require(UUID16(parsing: Self.source))
        let correlation = try #require(UUID16(parsing: Self.objectID))
        Self.payload(count, repeating: "p0", profile: profile).withUnsafeBufferPointer { buffer in
            let payload = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            var processor = ProtocolProcessor<4>(wireCodec: WireCodec(profile: profile))
            var sink = InlineProtocolActionSink<4>()
            #expect(processor.processOutbound(.advertise(sourceID: source, payload: payload), sink: &sink)
                    == .rejected(.malformedPayload))
            // A JSON Update has no types to publish on. A CBOR frame with a
            // repeated key at any level is malformed.
            #expect(processor.processOutbound(
                .update(sourceID: source, correlationID: correlation, payload: payload, requestTimeoutMS: nil), sink: &sink
            ) == .rejected(profile == .coaty3JSON ? .malformedFrame : .malformedPayload))
            #expect(sink.count == 0)
        }
    }

    @Test("the role and the delivery key are read among many properties", arguments: [24, 25, 100], profiles)
    func roleAndDeliveryKey(count: Int, profile: WireProfile) throws {
        let reader = ProtocolPayloadReader(codec: WireCodec(profile: profile))
        try Self.withFrame("ADV:IoSource", Self.payload(count, profile: profile), profile) { frame in
            #expect(reader.advertisedObject(in: frame.payload)?.role == .ioSource)
            guard case .advertiseFilter(let objectType) = reader.deliveryKey(
                for: frame, objectType: reader.advertisedObject(in: frame.payload)?.objectType
            ) else {
                Issue.record("expected the object type")
                return
            }
            #expect(objectType.equals("com.example.Wide"))
        }
    }

    // MARK: - Helpers

    /// The fields that the processor reads come after all other properties.
    private static func payload(_ count: Int, repeating repeated: String? = nil, profile: WireProfile) -> [UInt8] {
        let numbers = (0..<(count - 3)).map { "p\($0)" }
        let texts = [("objectType", "com.example.Wide"), ("coreType", "IoSource"), ("objectId", objectID)]
        guard profile == .axoloty1CBOR else {
            var members = numbers.map { #""\#($0)":0"# } + texts.map { #""\#($0.0)":"\#($0.1)""# }
            if let repeated { members.append(#""\#(repeated)":0"#) }
            return Array(#"{"object":{\#(members.joined(separator: ","))}}"#.utf8)
        }
        var bytes = head(5, 1) + text("object") + head(5, count + (repeated == nil ? 0 : 1))
        for key in numbers { bytes += text(key) + [0] }
        for (key, value) in texts { bytes += text(key) + text(value) }
        if let repeated { bytes += text(repeated) + [0] }
        return bytes
    }

    private static func head(_ major: UInt8, _ count: Int) -> [UInt8] {
        count < 24 ? [major << 5 | UInt8(count)] : [major << 5 | 24, UInt8(count)]
    }

    private static func text(_ value: String) -> [UInt8] {
        head(3, value.utf8.count) + Array(value.utf8)
    }

    private static func withFrame<R>(
        _ event: String, _ payload: [UInt8], _ profile: WireProfile, _ body: (BorrowedProtocolFrame) throws -> R
    ) throws -> R {
        let prefix = profile == .coaty3JSON ? "coaty/3" : "axoloty/1"
        return try Array("\(prefix)/test/\(event)/\(source)".utf8).withUnsafeBufferPointer { topic in
            try payload.withUnsafeBufferPointer { bytes in
                try body(try BorrowedProtocolFrame(
                    topic: TopicView(topicBytes: topic.baseAddress!, length: topic.count),
                    payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
                ))
            }
        }
    }

    private static func receive(
        _ event: String, _ payload: [UInt8], _ profile: WireProfile, into processor: inout ProtocolProcessor<2>
    ) throws -> ProtocolProcessOutcome {
        try withFrame(event, payload, profile) { frame in
            var sink = InlineProtocolActionSink<2>()
            return processor.processInbound(.profile(frame), nowMS: 1, sink: &sink)
        }
    }
}
