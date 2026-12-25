// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) @testable import AxolotyWire
import Testing

struct WireFrameCapacityTests {
    @Test
    func legacyWriterUsesCallerCapacityAndKeepsRawValidationLimits() {
        let text = [UInt8](repeating: 0x61, count: 3_000)
        var output = [UInt8](repeating: 0, count: 4_096)
        text.withUnsafeBufferPointer { input in
            let value = ByteSlice(bytes: input.baseAddress!, length: input.count)
            output.withUnsafeMutableBufferPointer { buffer in
                let base = buffer.baseAddress!
                for profile in WireProfile.allCases {
                    let legacy = WireCodec(profile: profile)
                    var writer = legacy.writer(buffer: base, capacity: buffer.count)
                    #expect(writer.capacity == buffer.count)
                    do {
                        try writer.writeEncodedStringValue(value)
                        #expect(writer.position == input.count + (profile == .coaty3JSON ? 2 : 3))
                    } catch { Issue.record(error) }
                    let bounded = WireCodec(profile: profile, maximumPayloadBytes: 2_048)
                    #expect(legacy.isValidBareValue(value))
                    #expect(!bounded.isValidBareValue(value))
                    var capped = bounded.writer(buffer: base, capacity: buffer.count)
                    #expect(capped.capacity == 2_048)
                    #expect(throws: WireEncodeError.bufferOverflow) { try capped.writeEncodedStringValue(value) }
                    let raw = (profile == .coaty3JSON ? [0x22] + text + [0x22] : [0x79, 0x0B, 0xB8] + text)
                    raw.withUnsafeBufferPointer { bytes in
                        writer.rewind(to: 0)
                        let fragment = ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
                        #expect(throws: WireEncodeError.invalidValue) { try writer.writeRawValue(fragment) }
                    }
                }
                var direct = WireWriter(buffer: base, capacity: buffer.count)
                #expect(direct.capacity == buffer.count)
                do {
                    try direct.writeEncodedStringValue(value)
                    #expect(direct.position == 3_002)
                } catch { Issue.record(error) }
            }
        }
    }

    @Test
    func legacyStringVisitorKeepsItsCallerBound() {
        let json: [UInt8] = [0x22] + Array(repeating: 0x61, count: 3_000) + [0x22]
        json.withUnsafeBufferPointer { bytes in
            let value = ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
            var count = 0
            do {
                try value.withStringScalars { _ in count += 1 }
                #expect(count == 3_000)
            } catch { Issue.record(error) }
            #expect(throws: WireDecodeError.self) {
                try WireValueReader(value, maximumPayloadBytes: 2_048).withStringScalars { _ in count += 1 }
            }
            #expect(count == 3_000)
        }
    }

    @Test
    func callerWorkspaceIsIndependentOfFrameCapacity() {
        let bytes = Array(#"{"k":true}"#.utf8)
        let codec = WireCodec(profile: .coaty3JSON, maximumPayloadBytes: .max)
        bytes.withUnsafeBufferPointer { buffer in
            var exact = InlineWireParserWorkspace<32>()
            var short = ShortWorkspace()
            let base = buffer.baseAddress!
            #expect(codec.reader(bytes: base, length: bytes.count, workspace: &exact).readBool("k") == true)
            let reader = codec.reader(bytes: base, length: bytes.count, workspace: &short)
            guard case .workspaceExceedsLimit? = reader.index.failure?.reason else {
                Issue.record("Physical workspace was too small")
                return
            }
            let limited = WireCodec(profile: .coaty3JSON, maximumPayloadBytes: 4)
            let oversized = limited.reader(bytes: base, length: .max, workspace: &short)
            guard case .payloadExceedsLimit? = oversized.index.failure?.reason else {
                Issue.record("Size must be checked before using the pointer or workspace")
                return
            }
        }
    }

    private struct ShortWorkspace: WireParserWorkspace, ~Copyable {
        var capacity: Int { Int.max }
        var actual = InlineWireParserWorkspace<31>()
        mutating func withStorage<R>(_ body: (UnsafeMutableBufferPointer<UInt8>) -> R) -> R {
            actual.withStorage(body)
        }
    }

    @Test
    func unalignedValuesRetainWideOffsetsAndStrictStringSyntax() {
        let text = String(repeating: "a", count: 70_000)
        let content = Array(#"{"a":"\#(text)\uD834\uDD1E😀","z":12}"#.utf8)
        let codec = WireCodec(profile: .coaty3JSON, maximumPayloadBytes: content.count)
        for shift in 0..<8 {
            let input = Array(repeating: UInt8(0), count: shift) + content
            input.withUnsafeBufferPointer { buffer in
                let base = buffer.baseAddress!.advanced(by: shift)
                let value = ByteSlice(bytes: base, length: content.count)
                let reader = codec.reader(bytes: base, length: content.count)
                #expect(reader.readInt("z") == 12)
                #expect(reader.readString("a")?.length == 70_016)
                #expect(!WireReader.isValidJSONValue(value))
                #expect(WireReader.isValidJSONValue(value, maximumPayloadBytes: content.count))
            }
        }
        for tail in [#"\uD800""#, #"\uDD1E""#, #"\q""#, "\n\"", "\\", ""] {
            let input = Array(("\"" + text + tail).utf8)
            input.withUnsafeBufferPointer { buffer in
                let value = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
                #expect(!WireReader.isValidJSONValue(value, maximumPayloadBytes: input.count))
            }
        }
    }

    @Test
    func directArrayVisitorsValidateBeforeDeliveringAnyElements() {
        let body = String(repeating: "b", count: 4_096)
        for suffix in ["]", ",]", "," + String(repeating: "0,", count: 511) + "0]"] {
            let bytes = Array((#"[{"nested":["\#(body)"]}"# + suffix).utf8)
            bytes.withUnsafeBufferPointer { input in
                let slice = ByteSlice(bytes: input.baseAddress!, length: input.count)
                var visited = 0
                do {
                    let reader = WireValueReader(slice, maximumPayloadBytes: input.count)
                    try reader.withBorrowedArrayElements { element in
                        do {
                            try element.withObjectFields { field in
                                field.withBorrowedValue { array in
                                    do {
                                        try array.withBorrowedArrayElements { text in
                                            #expect(text.length == 4_098)
                                            visited += 1
                                        }
                                    } catch { Issue.record(error) }
                                }
                            }
                        } catch { Issue.record(error) }
                    }
                    #expect(suffix == "]")
                } catch { #expect(suffix != "]") }
                #expect(visited == (suffix == "]" ? 1 : 0))
            }
        }
    }

    @Test
    func configuredRawFieldsAndBorrowedMessagesShareTheBound() {
        let json = Array((#"[{"k":""# + String(repeating: "x", count: 3_000) + #""}]"#).utf8)
        let cbor: [UInt8] = [0x81, 0x59, 0x0B, 0xB8] + Array(repeating: 0xFE, count: 3_000)
        for (profile, value) in [(WireProfile.coaty3JSON, json), (.axoloty1CBOR, cbor)] {
            let codec = WireCodec(profile: profile, maximumPayloadBytes: 4_096)
            let topic: StaticString = profile == .coaty3JSON
                ? "coaty/3/test/CHN:fixture/00000000-0000-4000-8000-000000000001"
                : "axoloty/1/test/CHN:fixture/00000000-0000-4000-8000-000000000001"
            do {
                let fields = try OwnedChannelWireData(codec: codec, object: nil, objects: value, privateData: nil)
                #expect(throws: WireDecodeError.self) {
                    _ = try OwnedChannelWireData(profile: profile, object: nil, objects: value, privateData: nil)
                }
                var output = [UInt8](repeating: 0, count: 4_096)
                try output.withUnsafeMutableBufferPointer { buffer in
                    var writer = codec.writer(buffer: buffer.baseAddress!, capacity: buffer.count)
                    try writer.beginObject()
                    try value.withUnsafeBufferPointer { bytes in
                        try writer.writeRawField("objects", ByteSlice(bytes: bytes.baseAddress!, length: bytes.count))
                    }
                    try writer.endObject()
                    let message = try BorrowedMessage.validated(
                        topicBytes: topic.utf8Start, topicLength: topic.utf8CodeUnitCount,
                        payloadBytes: buffer.baseAddress!, payloadLength: writer.position, maximumPayloadBytes: 4_096
                    )
                    let owned = try message.ownedEvent()
                    #expect(owned == .channel(fields))
                    #expect(throws: WireDecodeError.self) {
                        _ = try BorrowedMessage.validated(
                            topicBytes: topic.utf8Start, topicLength: 257, payloadBytes: buffer.baseAddress!,
                            payloadLength: writer.position, maximumPayloadBytes: 4_096
                        )
                    }
                }
            } catch { Issue.record(error) }
        }
    }

    @Test
    func cborDeclaredLengthsCannotOverflowTheOffset() {
        let bytes: [UInt8] = [0xA1, 0x61, 0x61, 0x7B, 0x7F] + Array(repeating: 0xFF, count: 7)
        bytes.withUnsafeBufferPointer { buffer in
            let base = buffer.baseAddress!
            let codec = WireCodec(profile: .axoloty1CBOR, maximumPayloadBytes: .max)
            let reader = codec.reader(bytes: base, length: buffer.count)
            #expect(reader.index.failure != nil)
            var scalar = CBORReader(bytes: base.advanced(by: 3), length: buffer.count - 3, maximumStringLength: .max)
            #expect(throws: WireDecodeError.self) { _ = try scalar.readTextString() }
        }
    }

    @Test
    func wideUnorderedCBORMapChecksDuplicatesAcrossLargeValues() {
        // A large UTF-8 value precedes unordered keys beyond the inline bitmap.
        let text = [UInt8](repeating: 0x61, count: 1_048_576)
        var bytes: [UInt8] = [0xA1, 0x61, 0x6B, 0xB8, 65, 0x18, 65, 0x7A, 0, 16, 0, 0]
        bytes += text
        for key in (1...64).reversed() {
            if key >= 24 { bytes.append(0x18) }
            bytes += [UInt8(key), 0]
        }
        let codec = WireCodec(profile: .axoloty1CBOR, maximumPayloadBytes: bytes.count)
        bytes.withUnsafeBufferPointer { buffer in
            let reader = codec.reader(bytes: buffer.baseAddress!, length: buffer.count)
            #expect(reader.index.failure == nil)
        }
        bytes[bytes.count - 2] = 2
        bytes.withUnsafeBufferPointer { buffer in
            let reader = codec.reader(bytes: buffer.baseAddress!, length: buffer.count)
            guard case .cborDuplicateMapKey? = reader.index.failure?.reason else {
                Issue.record("Skipped duplicate key in unordered map")
                return
            }
        }
    }

    @Test
    func deeplyMalformedFramesStopAtTheFixedStack() {
        let json: [UInt8] = [0x7B, 0x22, 0x61, 0x22, 0x3A] + Array(repeating: 0x5B, count: 100_000)
        let cbor: [UInt8] = [0xA1, 0x61, 0x61] + Array(repeating: 0x81, count: 100_000)
        for (profile, bytes) in [(WireProfile.coaty3JSON, json), (.axoloty1CBOR, cbor)] {
            bytes.withUnsafeBufferPointer { buffer in
                let reader = WireCodec(profile: profile, maximumPayloadBytes: bytes.count)
                    .reader(bytes: buffer.baseAddress!, length: buffer.count)
                #expect(reader.index.failure?.byteOffset == (profile == .coaty3JSON ? 36 : 34))
            }
        }
    }
}

extension WireFrameCapacityTests {
    @Test
    func fixedParserStorage() {
        let containers = MemoryLayout<WireNestingStorage<CBORReader.Container>>.stride
        let marks = MemoryLayout<CBORReader.MapKeyStarts>.stride
        let json = MemoryLayout<WireJSONScanner>.stride
        let arrays = MemoryLayout<WireArrayElements>.stride
        let reader = MemoryLayout<WireReader>.stride
        print("parser layout reader=\(reader) jsonScanner=\(json) directArray=\(arrays) cborStack=\(containers) cborKeyMarks=\(marks)")
        #expect(WireBufferConfig.maxCBORNestingDepth == 32)
        #expect(WireBufferConfig.maxIndexedFields == 24)
        #expect(WireBufferConfig.maxPayloadSize == 2_048)
        #expect(WireBufferConfig.maxTopicLength == 256)
        #expect(EmbeddedWireParserWorkspace().capacity == 2_056)
    }
}

extension WireFrameCapacityTests {
    /// Without a limit, each unsorted key beyond the bitmap is compared with
    /// every earlier key, and one large frame can occupy the reader for hours.
    @Test
    func unorderedCBORMapHasABoundedDuplicateCheck() {
        func failure(keys: some Sequence<Int>, count: Int) -> WireDecodeError.Reason? {
            var bytes: [UInt8] = [0xA1, 0x61, 0x6B]
            if let short = UInt16(exactly: count) {
                bytes.append(0xB9)
                bytes += withUnsafeBytes(of: short.bigEndian) { Array($0) }
            } else {
                bytes.append(0xBA)
                bytes += withUnsafeBytes(of: UInt32(count).bigEndian) { Array($0) }
            }
            for key in keys {
                bytes.append(0x1A)
                bytes += withUnsafeBytes(of: UInt32(key + 65_536).bigEndian) { Array($0) }
                bytes.append(0)
            }
            let codec = WireCodec(profile: .axoloty1CBOR, maximumPayloadBytes: bytes.count)
            return bytes.withUnsafeBufferPointer { buffer in
                codec.reader(bytes: buffer.baseAddress!, length: buffer.count).index.failure?.reason
            }
        }
        #expect(failure(keys: 0..<200_000, count: 200_000) == nil)
        #expect(failure(keys: (0..<1_000).reversed(), count: 1_000) == nil)
        guard case .payloadExceedsLimit? = failure(keys: (0..<200_000).reversed(), count: 200_000) else {
            Issue.record("Accepted an unsorted map beyond the work limit")
            return
        }
        guard case .cborDuplicateMapKey? = failure(keys: Array((1..<1_000).reversed()) + [1], count: 1_000) else {
            Issue.record("Skipped a duplicate key within the work limit")
            return
        }
    }

    /// All fields of a root map share one work limit. A frame gains nothing if
    /// it spreads unsorted keys over several fields.
    @Test
    func unorderedCBORMapsShareOneWorkLimit() {
        func failure(fieldCount: Int) -> WireDecodeError.Reason? {
            var bytes: [UInt8] = [0xA0 + UInt8(fieldCount)]
            for field in 0..<fieldCount {
                bytes += [0x61, 0x61 + UInt8(field), 0xB9]
                bytes += withUnsafeBytes(of: UInt16(1_000).bigEndian) { Array($0) }
                for key in (0..<1_000).reversed() {
                    bytes.append(0x1A)
                    bytes += withUnsafeBytes(of: UInt32(key + 65_536).bigEndian) { Array($0) }
                    bytes.append(0)
                }
            }
            return indexFailure(of: bytes, profile: .axoloty1CBOR)
        }
        #expect(failure(fieldCount: 1) == nil)
        guard case .payloadExceedsLimit? = failure(fieldCount: 3) else {
            Issue.record("Each field received its own work limit")
            return
        }
    }

    /// Long root keys that differ only at the end are compared with each other
    /// up to a fixed limit.
    @Test(arguments: WireProfile.allCases)
    func longRootKeysHaveABoundedDuplicateCheck(profile: WireProfile) {
        func failure(keyLength: Int, isLastRepeated: Bool = false) -> WireDecodeError.Reason? {
            var bytes: [UInt8] = profile == .coaty3JSON ? [0x7B] : [0xB8, 24]
            for field in 0..<24 {
                let ending = 0x61 + UInt8(isLastRepeated && field == 23 ? 22 : field)
                let key = [UInt8](repeating: 0x61, count: keyLength - 1) + [ending]
                if profile == .coaty3JSON {
                    bytes += (field == 0 ? [0x22] : [0x2C, 0x22]) + key + [0x22, 0x3A, 0x30]
                } else {
                    bytes += [0x7A] + withUnsafeBytes(of: UInt32(keyLength).bigEndian) { Array($0) } + key + [0]
                }
            }
            if profile == .coaty3JSON { bytes.append(0x7D) }
            return indexFailure(of: bytes, profile: profile)
        }
        // CBOR requires a five-byte head from 65,536 bytes on.
        guard case .payloadExceedsLimit? = failure(keyLength: 70_000) else {
            Issue.record("Accepted long keys beyond the work limit")
            return
        }
        guard profile == .coaty3JSON else { return }
        #expect(failure(keyLength: 3_700) == nil)
        guard case .duplicateField? = failure(keyLength: 3_700, isLastRepeated: true) else {
            Issue.record("Skipped a duplicate key within the work limit")
            return
        }
    }

    private func indexFailure(of bytes: [UInt8], profile: WireProfile) -> WireDecodeError.Reason? {
        let codec = WireCodec(profile: profile, maximumPayloadBytes: bytes.count)
        return bytes.withUnsafeBufferPointer { buffer in
            codec.reader(bytes: buffer.baseAddress!, length: buffer.count).index.failure?.reason
        }
    }
}
