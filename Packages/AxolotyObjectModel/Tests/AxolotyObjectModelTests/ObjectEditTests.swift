// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire
import Testing
@testable import AxolotyObjectModel

private func slice(_ value: StaticString) -> ByteSlice {
    ByteSlice(bytes: value.utf8Start, length: value.utf8CodeUnitCount)
}

@Suite("Object edits")
struct ObjectEditTests {
    /// Unescaped content must not close the string early and add a field.
    @Test("encoded string content stays inside its field", arguments: [
        "x\",\"evil\":\"y", "\\", "bad \\q escape", "line\nbreak", "\\u12",
    ])
    func encodedStringContentStaysInsideItsField(content: String) throws {
        var object = try BoundedDynamicObject<128, 4>(decoding: slice("{\"a\":1}"))
        let bytes = Array(content.utf8)
        bytes.withUnsafeBufferPointer { buffer in
            let value = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            #expect(throws: ObjectError(.invalidEditValue)) {
                try object.edit { try $0.setEncodedString("text", value: value) }
            }
        }
        let unchanged = object.encodedEquals("{\"a\":1}")
        #expect(unchanged)
    }

    @Test("a trailing backslash cannot join two staged strings")
    func trailingBackslashCannotJoinStagedStrings() throws {
        var object = try BoundedDynamicObject<128, 4>(decoding: slice("{}"))
        #expect(throws: ObjectError(.invalidEditValue)) {
            try object.edit { editor in
                try editor.setEncodedString("a", value: slice("x\\"))
                try editor.setEncodedString("b", value: slice(",\"evil\":\"y"))
            }
        }
    }

    @Test("escaped string content is kept as written")
    func escapedStringContentIsKept() throws {
        var object = try BoundedDynamicObject<128, 4>(decoding: slice("{}"))
        try object.edit { editor in
            try editor.setEncodedString("text", value: slice("a\\\"b\\u00e9\\\\"))
            try editor.setEncodedString("empty", value: slice(""))
        }
        let matches = object.encodedEquals("{\"text\":\"a\\\"b\\u00e9\\\\\",\"empty\":\"\"}")
        #expect(matches)
    }

    @Test("edits find a source key that is written with escapes")
    func editsFindEscapedSourceKeys() throws {
        var object = try BoundedDynamicObject<128, 4>(decoding: slice("{\"\\u0061b\":1,\"c\":2}"))
        try object.edit { try $0.set("ab", to: .number("3")) }
        let replaced = object.encodedEquals("{\"\\u0061b\":3,\"c\":2}")
        #expect(replaced)
        try object.edit { try $0.remove("ab") }
        let removed = object.encodedEquals("{\"c\":2}")
        #expect(removed)
    }

    @Test("a longer source key is not mistaken for an edited key")
    func longerSourceKeyIsKept() throws {
        var object = try BoundedDynamicObject<128, 4>(decoding: slice("{\"abc\":1}"))
        try object.edit { try $0.set("ab", to: .number("2")) }
        let matches = object.encodedEquals("{\"abc\":1,\"ab\":2}")
        #expect(matches)
    }

    @Test("the last operation on a key wins")
    func lastOperationWins() throws {
        var object = try BoundedDynamicObject<128, 4>(decoding: slice("{\"old\":0}"))
        try object.edit { editor in
            try editor.set("twice", to: .number("1"))
            try editor.set("twice", to: .number("2"))
            try editor.set("dropped", to: .number("3"))
            try editor.remove("dropped")
            try editor.remove("back")
            try editor.set("back", to: .number("4"))
            try editor.remove("old")
            try editor.set("old", to: .number("5"))
        }
        let matches = object.encodedEquals("{\"old\":5,\"twice\":2,\"back\":4}")
        #expect(matches)
    }

    @Test("an object uses its declared capacity beyond the default frame")
    func objectUsesDeclaredCapacity() throws {
        let filler = String(repeating: "a", count: 3_000)
        let encoded = Array("""
        {"objectId":"33333333-3333-4333-8333-333333333333","objectType":"com.example.Large",\
        "name":"Large","coreType":"CoatyObject","text":"\(filler)","count":1}
        """.utf8)
        #expect(encoded.count > WireBufferConfig.maxPayloadSize)
        try encoded.withUnsafeBufferPointer { buffer in
            let bytes = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            var object = try BoundedDynamicObject<4_096, 8>(decoding: bytes)
            try object.edit { try $0.set("count", to: .number("2")) }
            var length = 0
            var count: Int64?
            object.withFields { fields in
                _ = fields.withValue(for: "text") { value in length = value.raw.length }
                _ = fields.withValue(for: "count") { value in _ = value.withNumber { count = $0.intValue } }
            }
            #expect(length == 3_002)
            #expect(count == 2)
            let name = try object.withEnvelope { (envelope: ObjectEnvelope<16, 16>) in envelope.name }
            #expect(name == BoundedEncodedText<16>("Large"))
            #expect(throws: ObjectError.self) { _ = try BoundedDynamicObject<2_048, 8>(decoding: bytes) }
        }
    }

    @Test("a predicate reads through a nested object beyond the default frame")
    func predicateReadsLargeNestedObject() throws {
        let filler = String(repeating: "a", count: 3_000)
        let encoded = Array("{\"outer\":{\"text\":\"\(filler)\",\"inner\":{\"count\":7}}}".utf8)
        try encoded.withUnsafeBufferPointer { buffer in
            let object = try BoundedDynamicObject<4_096, 8>(
                decoding: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            )
            let direct = try ObjectPredicate<4, 4, 4, 64>(decoding: slice("{\"conditions\":[\"outer.inner.count\",[7,7]]}"))
            let absent = try ObjectPredicate<4, 4, 4, 64>(decoding: slice("{\"conditions\":[\"outer.inner\",[10]]}"))
            let found = direct.matches(object: object)
            let missing = absent.matches(object: object)
            #expect(found)
            #expect(!missing)
        }
    }
}
