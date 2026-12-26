// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import AxolotyWire
import Testing

private let formats: [WireProfile] = [.coaty3JSON, .axoloty1CBOR]
private typealias Emit = (inout WireWriter) throws(WireEncodeError) -> Void

private func emptyChild(_: inout WireWriter) throws(WireEncodeError) {}

private func multipleValues(_ child: inout WireWriter) throws(WireEncodeError) {
    try child.writeInt(0)
    try child.writeInt(1)
}

private func repeatedKey(_ child: inout WireWriter) throws(WireEncodeError) {
    try child.beginObject()
    try child.writeNullField("a")
    try child.writeComma()
    try child.writeNullField("a")
    try child.endObject()
}

private func encode(_ profile: WireProfile, _ emit: Emit) throws -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: 600)
    return try bytes.withUnsafeMutableBufferPointer { buffer in
        var writer = WireCodec(profile: profile).writer(buffer: buffer.baseAddress!, capacity: buffer.count)
        try emit(&writer)
        return Array(buffer.prefix(writer.position))
    }
}

private func splice(_ key: StaticString, into parent: inout WireWriter, _ emit: Emit) throws(WireEncodeError) {
    var bytes = [UInt8](repeating: 0, count: 600)
    let profile = parent.profile
    try bytes.withUnsafeMutableBufferPointer { (buffer) throws(WireEncodeError) in
        var child = WireCodec(profile: profile).writer(buffer: buffer.baseAddress!, capacity: buffer.count)
        try emit(&child)
        try parent.writeRawField(key, ByteSlice(bytes: buffer.baseAddress!, length: child.position))
    }
}

private func text(_ value: StaticString) -> ByteSlice {
    ByteSlice(bytes: value.utf8Start, length: value.utf8CodeUnitCount)
}

@Suite
struct WireNestedEncodingTests {
    @Test(arguments: formats)
    func nestedFields(_ profile: WireProfile) throws {
        let bytes = try encode(profile) { (writer: inout WireWriter) throws(WireEncodeError) in
            try writer.beginObject()
            try writer.writeNullField("zz")
            try writer.writeComma()
            try splice("a", into: &writer) { (child: inout WireWriter) throws(WireEncodeError) in
                try child.beginObject()
                try child.writeStringField("z", text("\"\\\n"))
                try child.writeComma()
                try splice("b", into: &child) { (item: inout WireWriter) throws(WireEncodeError) in
                    try item.beginArray()
                    try item.endArray()
                }
                try child.endObject()
            }
            try writer.endObject()
        }
        if profile == .coaty3JSON {
            #expect(bytes == Array(#"{"zz":null,"a":{"z":"\"\\\n","b":[]}}"#.utf8))
        } else {
            #expect(bytes == [0xA2, 0x61, 97, 0xA2, 0x61, 98, 0x80, 0x61, 122, 0x63, 34, 92, 10, 0x62, 122, 122, 0xF6])
        }
    }

    @Test(arguments: formats, [0, 23, 24, 255, 256])
    func arrayHeads(_ profile: WireProfile, count: Int) throws {
        let bytes = try encode(profile) { (writer: inout WireWriter) throws(WireEncodeError) in
            try writer.beginObject()
            try splice("a", into: &writer) { (child: inout WireWriter) throws(WireEncodeError) in
                try child.beginArray()
                for index in 0..<count {
                    if index > 0 { try child.writeComma() }
                    try child.writeInt(0)
                }
                try child.endArray()
            }
            try writer.endObject()
        }
        if profile == .coaty3JSON {
            let list = Array(repeating: "0", count: count).joined(separator: ",")
            #expect(bytes == Array("{\"a\":[\(list)]}".utf8))
        } else {
            let head: [UInt8] = count < 24 ? [0x80 + UInt8(count)] : count < 256 ? [0x98, UInt8(count)] : [0x99, 1, 0]
            #expect(bytes == [0xA1, 0x61, 97] + head + Array(repeating: 0, count: count))
        }
    }

    @Test(arguments: formats)
    func invalidChildren(_ profile: WireProfile) {
        let invalid: [Emit] = [emptyChild, multipleValues, repeatedKey]
        for emit in invalid {
            #expect(throws: WireEncodeError.invalidValue) {
                try encode(profile) { (writer: inout WireWriter) throws(WireEncodeError) in
                    try writer.beginObject()
                    try splice("a", into: &writer, emit)
                }
            }
        }
    }

    @Test(arguments: formats, [0, 23, 24])
    func mapHeads(_ profile: WireProfile, count: Int) throws {
        let keys: [StaticString] = [
            "a", "b", "c", "d", "e", "f", "g", "h", "i", "j", "k", "l",
            "m", "n", "o", "p", "q", "r", "s", "t", "u", "v", "w", "x"
        ]
        let bytes = try encode(profile) { (writer: inout WireWriter) throws(WireEncodeError) in
            try writer.beginObject()
            try splice("a", into: &writer) { (child: inout WireWriter) throws(WireEncodeError) in
                try child.beginObject()
                for (index, key) in keys.prefix(count).reversed().enumerated() {
                    if index > 0 { try child.writeComma() }
                    try child.writeNullField(key)
                }
                try child.endObject()
            }
            try writer.endObject()
        }
        if profile == .coaty3JSON {
            let fields = keys.prefix(count).reversed().map { "\"\($0)\":null" }.joined(separator: ",")
            #expect(bytes == Array("{\"a\":{\(fields)}}".utf8))
        } else {
            var expected: [UInt8] = [0xA1, 0x61, 97]
            expected += count == 24 ? [0xB8, 24] : [0xA0 + UInt8(count)]
            for key in keys.prefix(count) { expected += [0x61, key.utf8Start[0], 0xF6] }
            #expect(bytes == expected)
        }
    }

    @Test(arguments: formats)
    func emptyValueAtCapacity(_ profile: WireProfile) throws {
        var bytes = [UInt8](repeating: 0xCC, count: 8)
        try bytes.withUnsafeMutableBufferPointer { buffer in
            var writer = WireCodec(profile: profile).writer(buffer: buffer.baseAddress!, capacity: 1)
            try writer.beginObject()
            // An empty value fits the remaining zero bytes. Validate it before writing the key.
            #expect(throws: WireEncodeError.invalidValue) { try splice("a", into: &writer, emptyChild) }
            #expect(writer.position == 1)
            #expect(writer.cborChunkCount == 0)
            #expect(buffer.dropFirst().allSatisfy { $0 == 0xCC })
            if profile == .axoloty1CBOR {
                try writer.endObject()
                #expect(buffer[0] == 0xA0)
            }
        }
    }
}
