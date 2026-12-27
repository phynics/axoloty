// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyProtocol) import AxolotyWire
import Testing

/// Each profile can run independently against the same byte fixtures as the mixed build.
@Suite
struct SelectedCodecTests {
    private let id = "11111111-1111-4111-8111-111111111111"

    private func text(_ string: String) -> [UInt8] {
        let bytes = Array(string.utf8)
        let head: [UInt8] = bytes.count < 24 ? [0x60 + UInt8(bytes.count)] : [0x78, UInt8(bytes.count)]
        return head + bytes
    }

    private func roundTrip<Value: WireDecodable & WireEncodable>(
        _ type: Value.Type, _ codec: WireCodec, _ input: [UInt8],
        check: (Value) throws -> Void = { _ in }
    ) throws {
        try input.withUnsafeBufferPointer { bytes in
            let pointer = try #require(bytes.baseAddress)
            #expect(throws: WireDecodeError.self) {
                try codec.reader(bytes: pointer, length: bytes.count - 1).validate()
            }
            let reader = codec.reader(bytes: pointer, length: bytes.count)
            let value = try Value(from: reader)
            try check(value)
            var output = [UInt8](repeating: 0, count: 512)
            let length = try output.withUnsafeMutableBufferPointer { buffer in
                var writer = codec.writer(buffer: try #require(buffer.baseAddress), capacity: buffer.count)
                try value.encode(to: &writer)
                return writer.position
            }
            #expect(Array(output.prefix(length)) == input)
        }
    }

    @Test func json() throws { try exercise(.coaty3JSON) }
    @Test func cbor() throws { try exercise(.axoloty1CBOR) }

    private func exercise(_ profile: WireProfile) throws {
        let codec = WireCodec(profile: profile, maximumPayloadBytes: 512)
        let json = profile == .coaty3JSON
        let prefix = json ? "coaty/3" : "axoloty/1"
        let other: WireProfile = json ? .axoloty1CBOR : .coaty3JSON
        let uuid = try #require(UUID16(parsing: id))
        let tagged: [UInt8] = [0xD8, 0x25, 0x50] + withUnsafeBytes(of: uuid.bytes) { Array($0) }
        let name = "温度\n\"°C\""
        let objectJSON = #"{"extra":"温度\n\"°C\"","objectId":"\#(id)","objectType":"example.Sensor"}"#
        var objectCBOR = [0xA3] + text("extra") + text(name)
        objectCBOR += text("objectId") + tagged
        objectCBOR += text("objectType") + text("example.Sensor")
        let object = json ? Array(objectJSON.utf8) : objectCBOR
        let frame = json ? Array(#"{"object":\#(objectJSON)}"#.utf8) : [0xA1] + text("object") + object
        for event in ["ADV:Sensor", "ADV::example.Sensor"] {
            let route = Array("\(prefix)/ns/\(event)/\(id)".utf8)
            try route.withUnsafeBufferPointer { bytes in
                let topic = TopicView(topicBytes: try #require(bytes.baseAddress), length: bytes.count)
                try topic.validate(profile: profile)
                #expect(topic.usesObjectTypeFilter == event.hasPrefix("ADV::"))
                do throws(WireDecodeError) {
                    try topic.validate(profile: other)
                    Issue.record("Accepted a route for the wrong profile")
                } catch {
                    guard case .malformedTopic = error.reason else { throw error }
                }
                try roundTrip(AdvertiseWireData.self, codec, frame) { value in
                    #expect(value.object.ownedBytes() == object)
                }
            }
        }
        try roundTrip(ResolveWireData.self, codec, frame) { value in
            #expect(value.object.ownedBytes() == object)
        }
        let discover = json ? Array(#"{"externalId":"温度\n\"°C\""}"#.utf8) : [0xA1] + text("externalId") + text(name)
        try roundTrip(DiscoverWireData.self, codec, discover) { value in
            var decoded = InlineArray<32, UInt8>(repeating: 0)
            let count = try codec.copyDecodedString(try #require(value.externalId), into: &decoded)
            let content = (0..<count).map { decoded[$0] }
            #expect(content == Array(name.utf8))
        }
        try checkIntegers(codec)
        let readings: [UInt8] = [0x84, 0x3A, 0x7F, 0xFF, 0xFF, 0xFF, 23, 0x18, 24, 0x1A, 0x7F, 0xFF, 0xFF, 0xFF]
        let payload = json ? Array("[-2147483648,23,24,2147483647]".utf8) : readings
        let reading = json ? Array(#"{"payload":[-2147483648,23,24,2147483647]}"#.utf8) : [0xA1] + text("payload") + payload
        try roundTrip(IoValueWireData.self, codec, reading) { value in
            #expect(value.payload.ownedBytes() == payload)
        }
        let deadvertise = json ? Array(#"{"objectIds":["\#(id)"]}"#.utf8) : [0xA1] + text("objectIds") + [0x81] + tagged
        try roundTrip(DeadvertiseWireData.self, codec, deadvertise)
        try deadvertise.withUnsafeBufferPointer { bytes in
            let reader = codec.reader(bytes: try #require(bytes.baseAddress), length: bytes.count)
            var ids: [UUID16] = []
            try reader.readUUIDElements("objectIds") { ids.append($0) }
            #expect(ids == [uuid])
        }
    }

    private func checkIntegers(_ codec: WireCodec) throws {
        let json = codec.profile == .coaty3JSON
        let fields = Array(#"{"object":{},"leaseMs":-2147483648,"ownerEpoch":2147483647}"#.utf8)
        var map = [0xA3] + text("object") + [0xA0]
        map += text("leaseMs") + [0x3A, 0x7F, 0xFF, 0xFF, 0xFF]
        map += text("ownerEpoch") + [0x1A, 0x7F, 0xFF, 0xFF, 0xFF]
        try roundTrip(AdvertiseWireData.self, codec, json ? fields : map) { value in
            #expect(value.leaseMS == Int(Int32.min))
            #expect(value.ownerEpoch == Int(Int32.max))
        }
        let badJSON = Array(#"{"object":{},"leaseMs":"1"}"#.utf8)
        let badCBOR = [0xA2] + text("object") + [0xA0] + text("leaseMs") + text("1")
        try (json ? badJSON : badCBOR).withUnsafeBufferPointer { bytes in
            let reader = codec.reader(bytes: try #require(bytes.baseAddress), length: bytes.count)
            do throws(WireDecodeError) {
                _ = try AdvertiseWireData(from: reader)
                Issue.record("Accepted a string in an integer field")
            } catch {
                guard case .invalidValue = error.reason else { throw error }
                #expect(error.field?.description == "leaseMs")
            }
        }
    }
}
