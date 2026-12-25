// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyProtocol) @_spi(AxolotyRuntimeAdapter) @testable import AxolotyWire
import Testing

private let objectID = "33333333-3333-4333-8333-333333333333"
private let profiles: [WireProfile] = [.coaty3JSON, .axoloty1CBOR]

private func cborHead(_ major: UInt8, _ count: Int) -> [UInt8] {
    if count < 24 { return [major << 5 | UInt8(count)] }
    if count < 256 { return [major << 5 | 24, UInt8(count)] }
    return [major << 5 | 25, UInt8(count >> 8), UInt8(count & 0xFF)]
}

private func text(_ value: String, _ profile: WireProfile) -> [UInt8] {
    profile == .coaty3JSON ? Array("\"\(value)\"".utf8) : cborHead(3, value.utf8.count) + Array(value.utf8)
}

private func object(_ fields: [(String, [UInt8])], _ profile: WireProfile) -> [UInt8] {
    guard profile == .coaty3JSON else {
        return fields.reduce(cborHead(5, fields.count)) { $0 + text($1.0, profile) + $1.1 }
    }
    let members = fields.map { text($0.0, profile) + [0x3A] + $0.1 }
    return [0x7B] + Array(members.joined(separator: [0x2C])) + [0x7D]
}

/// The identifying fields come last, so that a read passes every other field.
private func properties(_ count: Int, repeating repeated: String? = nil, _ profile: WireProfile) -> [(String, [UInt8])] {
    let zero: [UInt8] = profile == .coaty3JSON ? [0x30] : [0]
    var fields = (0..<(count - 3)).map { ("p\($0)", zero) }
    fields.append(("objectType", text("com.example.Wide", profile)))
    fields.append(("coreType", text("CoatyObject", profile)))
    fields.append(("objectId", text(objectID, profile)))
    if let repeated { fields.append((repeated, zero)) }
    return fields
}

private func ownedEventFailure(_ event: String, _ payload: [UInt8], _ profile: WireProfile) -> String? {
    let prefix = profile == .coaty3JSON ? "coaty/3" : "axoloty/1"
    let topic = Array("\(prefix)/test/\(event)/\(objectID)".utf8)
    return topic.withUnsafeBufferPointer { topicBuffer in
        payload.withUnsafeBufferPointer { payloadBuffer in
            let message = BorrowedMessage(
                topicBytes: topicBuffer.baseAddress!, topicLength: topicBuffer.count,
                payloadBytes: payloadBuffer.baseAddress!, payloadLength: payloadBuffer.count
            )
            do throws(WireDecodeError) {
                _ = try message.ownedEvent()
                return nil
            } catch {
                return "\(error.reason)"
            }
        }
    }
}

private func nestedFailure(_ json: [UInt8]) -> WireDecodeError? {
    json.withUnsafeBufferPointer { nestedJSONFailure($0) }
}

@Suite("Nested objects")
struct WireNestedObjectTests {
    // MARK: - Owned events

    @Test("an owned event accepts any number of nested properties", arguments: [24, 25, 100], profiles)
    func ownedEventProperties(count: Int, profile: WireProfile) {
        let value = object(properties(count, profile), profile)
        #expect(ownedEventFailure("ADV:CoatyObject", object([("object", value)], profile), profile) == nil)
        #expect(ownedEventFailure("CHN:fixture", object([("object", value)], profile), profile) == nil)
        #expect(ownedEventFailure(
            "CHN:fixture", object([("privateData", value)], profile), profile
        ) == nil)
    }

    @Test("an owned event refuses a repeated nested key", arguments: [23, 24, 25, 99], profiles)
    func ownedEventRepeatedKey(count: Int, profile: WireProfile) {
        for repeated in ["p0", "p\(count - 4)", "objectId"] {
            let value = object(properties(count, repeating: repeated, profile), profile)
            let payload = object([("object", value)], profile)
            // The CBOR frame reader refuses it before the owned check.
            let expected = profile == .coaty3JSON ? "duplicateField" : "cborDuplicateMapKey"
            #expect(ownedEventFailure("CHN:fixture", payload, profile) == expected, "\(repeated)")
        }
    }

    @Test("the root of a frame keeps its limit", arguments: profiles)
    func rootLimit(profile: WireProfile) {
        #expect(ownedEventFailure("CHN:fixture", object(properties(24, profile), profile), profile) == nil)
        #expect(ownedEventFailure("CHN:fixture", object(properties(25, profile), profile), profile) == "fieldIndexOverflow")
    }

    @Test("the first error in the bytes wins")
    func firstErrorWins() {
        #expect("\(nestedFailure(Array(#"{"a":1,"a":2,"b":}"#.utf8))!.reason)" == "duplicateField")
        guard case .unexpectedToken? = nestedFailure(Array(#"{"a":1,"b":?,"a":2}"#.utf8))?.reason else {
            Issue.record("the syntax error comes first")
            return
        }
    }

    // MARK: - Writer

    @Test("a raw field can have more properties than the root", arguments: [24, 25, 100], profiles)
    func rawField(count: Int, profile: WireProfile) throws {
        let value = object(properties(count, profile), profile)
        let written = try write(value, profile) { writer, slice in
            try writer.beginObject()
            try writer.writeRawField("object", slice)
            try writer.endObject()
        }
        #expect(written == object([("object", value)], profile))

        let repeated = object(properties(count, repeating: "p0", profile), profile)
        #expect(throws: WireEncodeError.invalidValue) {
            try write(repeated, profile) { writer, slice in
                try writer.beginObject()
                try writer.writeRawField("object", slice)
                try writer.endObject()
            }
        }
    }

    @Test("a raw value can be a root and keeps the limit", arguments: profiles)
    func rawValue(profile: WireProfile) throws {
        #expect(throws: WireEncodeError.invalidValue) {
            try write(object(properties(25, profile), profile), profile) { writer, slice in
                try writer.writeRawValue(slice)
            }
        }
    }

    private func write(
        _ value: [UInt8], _ profile: WireProfile, _ body: (inout WireWriter, ByteSlice) throws -> Void
    ) throws -> [UInt8] {
        var output = [UInt8](repeating: 0, count: 8_192)
        let count = try output.withUnsafeMutableBufferPointer { buffer in
            try value.withUnsafeBufferPointer { input in
                var writer = WireCodec(profile: profile).writer(buffer: buffer.baseAddress!, capacity: buffer.count)
                try body(&writer, ByteSlice(bytes: input.baseAddress!, length: input.count))
                return writer.position
            }
        }
        return Array(output.prefix(count))
    }

    // MARK: - Reads without an index

    @Test("a nested object reads as the indexed reader does", arguments: [
        #"{"coreType":"IoSource","objectId":"33333333-3333-4333-8333-333333333333"}"#,
        #" { "a" : { "coreType" : "No" , "b" : [ { "objectId" : 1 } , "}" ] } , "coreType" : "Yes" } "#,
        #"{"a":"\"coreType\":\"No\"","b":"\\","coreType":"Yes"}"#,
        #"{"a":-1.5e3,"b":true,"c":null,"core\u0054ype":"Y\u0065s"}"#,
        #"{"coreType":7,"objectId":"not-a-uuid"}"#,
        #"{"coreType":"","objectId":null}"#,
        #"{"a":[],"b":{},"c":""}"#,
        "{}",
        "{ }",
    ])
    func readsMatchTheIndexedReader(json: String) throws {
        let value = Array(json.utf8)
        let frame = Array(#"{"other":{"coreType":"No"},"object":"#.utf8) + value + Array("}".utf8)
        try value.withUnsafeBufferPointer { valueBuffer in
            try frame.withUnsafeBufferPointer { frameBuffer in
                let codec = WireCodec(profile: .coaty3JSON)
                let indexed = codec.reader(bytes: valueBuffer.baseAddress!, length: valueBuffer.count)
                let nested = try #require(
                    codec.reader(bytes: frameBuffer.baseAddress!, length: frameBuffer.count).nestedObject("object")
                )
                #expect(nested.hasValidKeys())
                #expect(nested.readString("coreType")?.ownedBytes() == indexed.readString("coreType")?.ownedBytes())
                #expect(nested.readUUID("objectId") == indexed.readUUID("objectId"))
                #expect(nested.readString("missing") == nil)
                expectIdentityMatchesSingleReads(nested)
            }
        }
    }

    /// The field walk skips eight bytes of a string at a time.
    @Test("a string of any length and content ends at its own quote", arguments: 0..<20)
    func stringEnds(length: Int) throws {
        // A quote and a backslash with a set high bit, and bytes next to both.
        for special in [#"\""#, #"\\"#, #"\u0022"#, "\u{A2}", "\u{DC}", "!", "#", "[", "]", "}", ","] {
            for position in 0...length {
                let content = String(repeating: "a", count: position) + special
                    + String(repeating: "b", count: length - position)
                let bytes = object([
                    (content, text(content, .coaty3JSON)), ("objectType", text(content, .coaty3JSON)),
                    ("objectId", text(objectID, .coaty3JSON)),
                ], .coaty3JSON)
                try bytes.withUnsafeBufferPointer { buffer in
                    let nested = try #require(WireCodec(profile: .coaty3JSON).nestedObject(
                        validating: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
                    ))
                    let identity = nested.readIdentity()
                    #expect(identity.objectID == UUID16(parsing: objectID), "\(content)")
                    let expected = Array(content.utf8)
                    #expect(identity.objectType.map { slice in
                        (0..<slice.length).map { slice.byte(at: $0) } == expected.map { Optional($0) }
                    } == true, "\(content)")
                }
            }
        }
    }

    @Test("a nested CBOR object needs text keys")
    func cborKeyKinds() throws {
        let tagged: [UInt8] = [0xD8, 0x25, 0x50] + Array(repeating: 7, count: 16)
        let nested: [UInt8] = [0x82, 0xA1, 0x01, 0x02, 0x41, 0x61]
        let valid = object([("a", nested), ("coreType", text("Yes", .axoloty1CBOR)), ("objectId", tagged)], .axoloty1CBOR)
        let integerKey: [UInt8] = [0xA2, 0x01, 0x02] + text("coreType", .axoloty1CBOR) + text("Yes", .axoloty1CBOR)
        for (value, isValid) in [(valid, true), (integerKey, false)] {
            try object([("object", value)], .axoloty1CBOR).withUnsafeBufferPointer { buffer in
                let reader = WireCodec(profile: .axoloty1CBOR).reader(bytes: buffer.baseAddress!, length: buffer.count)
                let object = try #require(reader.nestedObject("object"))
                #expect(object.hasValidKeys() == isValid)
                guard isValid else { return }
                #expect(object.readString("coreType")?.ownedBytes() == Array("Yes".utf8))
                #expect(object.readString("a") == nil)
                #expect(object.readUUID("objectId") == reader.nestedObject("object")?.readUUID("objectId"))
                #expect(object.readUUID("objectId")?.bytes.0 == 7)
                expectIdentityMatchesSingleReads(object)
            }
        }
    }

    @Test("an object outside a frame is validated first", arguments: profiles)
    func validatesStandaloneObjects(profile: WireProfile) {
        let codec = WireCodec(profile: profile)
        func id(_ bytes: [UInt8]) -> UUID16? {
            bytes.withUnsafeBufferPointer { buffer in
                codec.nestedObject(validating: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))?
                    .readUUID("objectId")
            }
        }
        let valid = object(properties(100, profile), profile)
        #expect(id(valid) == UUID16(parsing: objectID))
        #expect(id(object(properties(100, repeating: "p0", profile), profile)) == nil)
        #expect(id(Array(valid.dropLast())) == nil)
        #expect(id(valid + [0x30]) == nil)
        // An array of text is not an object with these keys.
        #expect(id(profile == .coaty3JSON ? Array(#"["objectId"]"#.utf8) : [0x81] + text("objectId", profile)) == nil)
    }

    @Test("the identity of an object is absent field by field", arguments: profiles)
    func identityOfUnusualObjects(profile: WireProfile) throws {
        let number: [UInt8] = profile == .coaty3JSON ? Array("1".utf8) : [0x01]
        let fields: [[(String, [UInt8])]] = [
            [],
            [("objectId", text("not-a-uuid", profile)), ("coreType", number), ("objectType", text("com.example.A", profile))],
            [("objectType", number), ("nested", object([("coreType", text("No", profile))], profile)), ("objectId", number)],
        ]
        for value in fields {
            try object([("object", object(value, profile))], profile).withUnsafeBufferPointer { buffer in
                let reader = WireCodec(profile: profile).reader(bytes: buffer.baseAddress!, length: buffer.count)
                expectIdentityMatchesSingleReads(try #require(reader.nestedObject("object")))
            }
        }
    }

    private func expectIdentityMatchesSingleReads(_ object: WireNestedObject) {
        let identity = object.readIdentity()
        #expect(identity.objectID == object.readUUID("objectId"))
        #expect(identity.coreType?.ownedBytes() == object.readString("coreType")?.ownedBytes())
        #expect(identity.objectType?.ownedBytes() == object.readString("objectType")?.ownedBytes())
    }

    @Test("several fields are read in one walk", arguments: profiles)
    func severalFields(profile: WireProfile) throws {
        let list = profile == .coaty3JSON ? Array("[1, {\"objectId\":2}]".utf8) : [0x82, 0x01, 0x02]
        let fields = [("list", list)] + properties(256, profile) + [("last", text("z", profile))]
        let value = object(fields, profile)
        try value.withUnsafeBufferPointer { buffer in
            let nested = try #require(WireCodec(profile: profile, maximumPayloadBytes: value.count).nestedObject(
                validating: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            ))
            let values = nested.readValues(["last", "missing", "objectId", "list"])
            #expect(values[0]?.ownedBytes() == text("z", profile))
            #expect(values[1] == nil)
            #expect(values[2]?.ownedBytes() == text(objectID, profile))
            #expect(values[3]?.ownedBytes() == list)
        }
    }

    // MARK: - Typed values

    @Test("a nested JSON value is written and counted at any size", arguments: [0, 1, 24, 25, 256, 300])
    func nestedJSONValue(count: Int) throws {
        let value = json((0..<count).map { "k\($0)" })
        #expect(fieldCount(value) == count)
        #expect(fieldCount([0x20, 0x0A] + value + [0x20]) == count)
        let written = try write(value, .coaty3JSON) { writer, slice in try writer.writeNestedJSONValue(slice) }
        #expect(written == value)
        for refused in [Array(value.dropLast()), value + value, []] {
            #expect(throws: WireEncodeError.invalidValue) {
                try write(refused + [0x20], .coaty3JSON) { writer, slice in try writer.writeNestedJSONValue(slice) }
            }
        }
    }

    @Test("counting the fields of any bytes ends", arguments: [
        "1", "[1,2]", "\"a\"", "{", "{\"", "{\"a", "{\"a\\", "{\"a\"", "{\"a\":", "{\"a\":1", "{\"a\":[", "{\"a\":\"\\",
    ])
    func malformedFieldCount(text: String) {
        #expect(fieldCount(Array(text.utf8)) <= 1)
    }

    private func fieldCount(_ bytes: [UInt8]) -> Int {
        bytes.withUnsafeBufferPointer {
            WireReader.jsonFieldCount(ByteSlice(bytes: $0.baseAddress!, length: $0.count))
        }
    }

    // MARK: - Repeated keys among many

    @Test("a repeated key is found in every pass", arguments: [
        (0, 1), (0, 999), (23, 24), (24, 25), (47, 48), (48, 49), (85, 86), (86, 87), (86, 999),
        (171, 172), (254, 255), (255, 256), (500, 999), (998, 999),
    ])
    func repeatedKeyInAnyPass(first: Int, second: Int) {
        var keys = (0..<1_000).map { "k\($0)" }
        #expect(nestedFailure(json(keys)) == nil)
        // The escape spells the same key.
        keys[second] = "\\u006b\(first)"
        guard case .duplicateField? = nestedFailure(json(keys))?.reason else {
            Issue.record("missed the repeated key")
            return
        }
    }

    @Test("different keys with one hash are not repeated keys")
    func equalHashes() {
        let pairs = [("q4usx9ez", "a554mfcj"), ("dl9zztf7", "oxdnpxn7"), ("0nd4n5ur", "qd9gwy10")]
        let keys = pairs.map(\.0) + (0..<60).map { "k\($0)" } + pairs.map(\.1)
        #expect(nestedFailure(json(keys)) == nil)
        #expect(nestedFailure(json(keys + ["a554mfcj"])) != nil)
    }

    @Test("the work of the passes is bounded")
    func boundedPasses() {
        // Each pass reads the large value. Two passes after the first fit.
        let value = [UInt8](repeating: 0x61, count: 6 * 1_024 * 1_024)
        for (count, isAccepted) in [(258, true), (259, false)] {
            let keys = (0..<(count - 1)).map { "k\($0)" }
            var bytes = json(keys)
            bytes.removeLast()
            bytes += Array(#","blob":""#.utf8) + value + Array(#""}"#.utf8)
            let failure = nestedFailure(bytes)
            if isAccepted {
                #expect(failure == nil)
            } else if case .payloadExceedsLimit? = failure?.reason {
                continue
            } else {
                Issue.record("expected the work limit, got \(String(describing: failure))")
            }
        }
    }

    private func json(_ keys: [String]) -> [UInt8] {
        Array("{\(keys.map { "\"\($0)\":0" }.joined(separator: ","))}".utf8)
    }
}
