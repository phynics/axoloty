// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
import AxolotyWire

extension WireCodecTests {
    @Test
    func unsupportedTagsDoNotWriteBytes() throws {
        var output = [UInt8](repeating: 0, count: 32)
        try output.withUnsafeMutableBufferPointer { buffer in
            var writer = WireCodec(profile: .axoloty1CBOR).writer(
                buffer: buffer.baseAddress!, capacity: buffer.count
            )
            #expect(throws: WireEncodeError.invalidValue) { try writer.writeTag(2) }
            #expect(writer.position == 0)
            try writer.beginObject()
            let fieldStart = writer.position
            #expect(throws: WireEncodeError.invalidValue) { try writer.writeTagField("time", 100) }
            #expect(writer.position == fieldStart)
        }
    }

    @Test
    func ownedTaggedValuesMatchReaderPolicy() throws {
        #expect(throws: WireEncodeError.invalidValue) {
            try OwnedIoValueWireData(cborTag: 2, taggedItem: [0])
        }
        #expect(throws: WireEncodeError.invalidValue) {
            try OwnedIoValueWireData(cborTag: 1, taggedItem: [0xC2, 0])
        }
        #expect(throws: WireEncodeError.invalidValue) {
            try OwnedIoValueWireData(cborTag: 37, taggedItem: [0])
        }
        let uuid = try OwnedIoValueWireData(
            cborTag: 37, taggedItem: [0x50] + [UInt8](repeating: 0, count: 16)
        )
        #expect(uuid.payload == [0xD8, 37, 0x50] + [UInt8](repeating: 0, count: 16))
    }

    @Test
    func cborKeysKeepLiteralBackslashes() throws {
        let literalKey = Array(#"a\u0062"#.utf8)
        let bytes: [UInt8] = [0xA2, 0x62, 0x61, 0x62, 1, 0x67] + literalKey + [2]
        try bytes.withUnsafeBufferPointer { buffer in
            let reader = WireCodec(profile: .axoloty1CBOR).reader(
                bytes: buffer.baseAddress!, length: buffer.count
            )
            try reader.validate()
            #expect(reader.readInt("ab") == 1)
            #expect(reader.readInt(#"a\u0062"#) == 2)
            var matches = 0
            try reader.withObjectFields { field in
                if field.keyEquals("ab") { matches += 1 }
            }
            #expect(matches == 1)
        }
    }
}
