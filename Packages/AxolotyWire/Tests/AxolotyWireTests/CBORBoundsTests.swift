// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import AxolotyWire
import Testing

/// Malformed-input, truncation, and nesting-bound tests for the deterministic
/// CBOR reader (`axoloty/1`, epic #977).
///
/// Each case asserts a structured ``WireDecodeError`` reason rather than a
/// trap or an out-of-bounds read.

// MARK: - Reason classification

private enum ReasonTag: Equatable {
    case unexpectedEndOfInput
    case cborIndefiniteLength
    case cborInvalidAdditionalInfo
    case cborNonMinimalInteger
    case cborUnexpectedMajorType
    case cborUnsupportedTag
    case cborDuplicateMapKey
    case cborNestingTooDeep
    case invalidNesting
    case cborUnsupportedSimpleValue
    case invalidUTF8
    case integerOverflow
    case malformedUUID
    case fieldIndexOverflow
    case payloadExceedsLimit
    case other
}

private func tag(_ reason: WireDecodeError.Reason) -> ReasonTag {
    switch reason {
    case .unexpectedEndOfInput: return .unexpectedEndOfInput
    case .cborIndefiniteLength: return .cborIndefiniteLength
    case .cborInvalidAdditionalInfo: return .cborInvalidAdditionalInfo
    case .cborNonMinimalInteger: return .cborNonMinimalInteger
    case .cborUnexpectedMajorType: return .cborUnexpectedMajorType
    case .cborUnsupportedTag: return .cborUnsupportedTag
    case .cborDuplicateMapKey: return .cborDuplicateMapKey
    case .cborNestingTooDeep: return .cborNestingTooDeep
    case .invalidNesting: return .invalidNesting
    case .cborUnsupportedSimpleValue: return .cborUnsupportedSimpleValue
    case .invalidUTF8: return .invalidUTF8
    case .integerOverflow: return .integerOverflow
    case .malformedUUID: return .malformedUUID
    case .fieldIndexOverflow: return .fieldIndexOverflow
    case .payloadExceedsLimit: return .payloadExceedsLimit
    default: return .other
    }
}

private func skipReason(
    _ bytes: [UInt8],
    maximumDepth: Int = WireBufferConfig.maxCBORNestingDepth,
    maximumStringLength: Int = WireBufferConfig.maxPayloadSize
) -> ReasonTag? {
    bytes.withUnsafeBufferPointer { buffer in
        var reader = CBORReader(
            bytes: buffer.baseAddress!,
            length: buffer.count,
            maximumDepth: maximumDepth,
            maximumStringLength: maximumStringLength
        )
        do {
            try reader.skipItem()
            return nil
        } catch let error as WireDecodeError {
            return tag(error.reason)
        } catch {
            return .other
        }
    }
}

/// Builds a map whose keys are distinct one-byte text strings.
private func singleKeyMapBytes(pairCount: Int) -> [UInt8] {
    var bytes: [UInt8] = []
    if pairCount < 24 {
        bytes.append(0xA0 | UInt8(pairCount))
    } else {
        bytes.append(0xB8)
        bytes.append(UInt8(pairCount))
    }
    for index in 0..<pairCount {
        bytes.append(0x61)
        bytes.append(UInt8(0x61 + index))
        bytes.append(0x00)
    }
    return bytes
}

// MARK: - Bounds

@Suite
struct CBORBoundsTests {
    @Test
    func indefiniteLengthItemsAreRejected() {
        // Indefinite-length byte string, text string, array, map, and break.
        #expect(skipReason([0x5F, 0x41, 0x00, 0xFF]) == .cborIndefiniteLength)
        #expect(skipReason([0x7F, 0x61, 0x61, 0xFF]) == .cborIndefiniteLength)
        #expect(skipReason([0x9F, 0x00, 0xFF]) == .cborIndefiniteLength)
        #expect(skipReason([0xBF, 0x00, 0x00, 0xFF]) == .cborIndefiniteLength)
        #expect(skipReason([0xFF]) == .cborIndefiniteLength)
    }

    @Test
    func nonMinimalIntegersAreRejected() {
        #expect(skipReason([0x18, 0x00]) == .cborNonMinimalInteger)
        #expect(skipReason([0x18, 0x17]) == .cborNonMinimalInteger)
        #expect(skipReason([0x19, 0x00, 0xFF]) == .cborNonMinimalInteger)
        #expect(skipReason([0x1A, 0x00, 0x00, 0xFF, 0xFF]) == .cborNonMinimalInteger)
        #expect(
            skipReason([0x1B, 0x00, 0x00, 0x00, 0x00, 0xFF, 0xFF, 0xFF, 0xFF])
                == .cborNonMinimalInteger
        )
    }

    @Test
    func reservedAdditionalInfoIsRejected() {
        #expect(skipReason([0x1C]) == .cborInvalidAdditionalInfo)
        #expect(skipReason([0x1D]) == .cborInvalidAdditionalInfo)
        #expect(skipReason([0x1E]) == .cborInvalidAdditionalInfo)
    }

    @Test
    func truncatedItemsAreRejected() {
        #expect(skipReason([0x18]) == .unexpectedEndOfInput)
        #expect(skipReason([0x19, 0x03]) == .unexpectedEndOfInput)
        #expect(skipReason([0x44, 0x01, 0x02]) == .unexpectedEndOfInput)
        #expect(skipReason([0x83, 0x01, 0x02]) == .unexpectedEndOfInput)
        #expect(skipReason([0x82, 0x61, 0x61]) == .unexpectedEndOfInput)
    }

    @Test
    func overlongStringIsRejectedBeforeTruncation() {
        // The declared length exceeds both the string limit and the input, so
        // the limit reason wins, matching `readString`.
        #expect(skipReason([0x5A, 0x00, 0x01, 0x00, 0x00]) == .payloadExceedsLimit)
    }

    @Test
    func undefinedSimpleValueIsRejected() {
        #expect(skipReason([0xF7]) == .cborUnsupportedSimpleValue)
    }

    @Test
    func unassignedAndReservedSimpleValuesAreRejected() {
        // Direct form: simple value 0 and 19 are unassigned.
        #expect(skipReason([0xE0]) == .cborUnsupportedSimpleValue)
        #expect(skipReason([0xF3]) == .cborUnsupportedSimpleValue)
        // Extended form: 24 is reserved and 32 is unassigned.
        #expect(skipReason([0xF8, 0x18]) == .cborUnsupportedSimpleValue)
        #expect(skipReason([0xF8, 0x20]) == .cborUnsupportedSimpleValue)
        // false, true, and null stay accepted.
        #expect(skipReason([0xF4]) == nil)
        #expect(skipReason([0xF5]) == nil)
        #expect(skipReason([0xF6]) == nil)
    }

    @Test
    func nonPreferredSimpleValueExtensionIsRejected() {
        // 0xF8 0x00 encodes simple value 0 in the extended form; the direct
        // form 0xE0 is required.
        #expect(skipReason([0xF8, 0x00]) == .cborNonMinimalInteger)
        // 0xF8 0x18 is simple value 24, a reserved extended-form value the
        // profile does not carry.
        #expect(skipReason([0xF8, 0x18]) == .cborUnsupportedSimpleValue)
    }

    @Test
    func nestingBeyondTheBoundIsRejected() {
        var bytes: [UInt8] = Array(repeating: 0x81, count: 40)
        bytes.append(0x00)
        #expect(skipReason(bytes) == .cborNestingTooDeep)

        // A shallow tree within the bound still skips cleanly.
        var shallow: [UInt8] = Array(repeating: 0x81, count: 8)
        shallow.append(0x00)
        #expect(skipReason(shallow) == nil)
    }

    @Test
    func unsupportedTagsAreRejected() {
        #expect(skipReason([0xC2, 0x42, 0x01, 0x00]) == .cborUnsupportedTag)
        #expect(skipReason([0xD8, 0x64, 0x00]) == .cborUnsupportedTag)
    }

    @Test
    func duplicateMapKeysAreRejected() {
        // { "a": 1, "a": 2 }
        #expect(skipReason([0xA2, 0x61, 0x61, 0x01, 0x61, 0x61, 0x02]) == .cborDuplicateMapKey)
        // { 1: "x", 1: "y" }
        #expect(skipReason([0xA2, 0x01, 0x61, 0x78, 0x01, 0x61, 0x79]) == .cborDuplicateMapKey)
        // { "a": 1, "b": 2 } is distinct and accepted.
        #expect(skipReason([0xA2, 0x61, 0x61, 0x01, 0x61, 0x62, 0x02]) == nil)
    }

    @Test
    func mapKeyIndexSaturatesWithStructuredOverflow() {
        // The configured field bound is indexed; one more key fails atomically.
        let within = singleKeyMapBytes(pairCount: WireBufferConfig.maxIndexedFields)
        #expect(skipReason(within) == nil)
        let over = singleKeyMapBytes(pairCount: WireBufferConfig.maxIndexedFields + 1)
        #expect(skipReason(over) == .fieldIndexOverflow)
    }

    @Test
    func invalidUTF8TextStringsAreRejected() {
        #expect(skipReason([0x61, 0xFF]) == .invalidUTF8)
        // An overlong two-byte encoding of NUL is invalid.
        #expect(skipReason([0x62, 0xC0, 0x80]) == .invalidUTF8)
        // A lone continuation byte is invalid.
        #expect(skipReason([0x61, 0x80]) == .invalidUTF8)
        // A valid two-byte sequence is accepted.
        #expect(skipReason([0x62, 0xC3, 0xBC]) == nil)
    }

    @Test
    func stringLengthLimitIsEnforced() throws {
        // 0x65 is a five-byte text string; the reader is limited to four.
        let content: [UInt8] = [0x65, 0x61, 0x61, 0x61, 0x61, 0x61]
        content.withUnsafeBufferPointer { buffer in
            var reader = CBORReader(
                bytes: buffer.baseAddress!,
                length: buffer.count,
                maximumStringLength: 4
            )
            #expect(throws: WireDecodeError.self) {
                _ = try reader.readTextString()
            }
        }
    }

    @Test
    func skipPathEnforcesStringLengthLimit() {
        // The skip path must enforce the same bound as `readString` before it
        // consumes the declared length.
        let content: [UInt8] = [0x65, 0x61, 0x61, 0x61, 0x61, 0x61]
        #expect(skipReason(content, maximumStringLength: 4) == .payloadExceedsLimit)
        // The same bytes decode when the bound is large enough.
        #expect(skipReason(content, maximumStringLength: 5) == nil)
    }

    @Test
    func readUUIDRejectsWrongTagAndLength() throws {
        // Tag 1 followed by a byte string is not a UUID.
        [UInt8]([0xC1, 0x50]).withUnsafeBufferPointer { buffer in
            var reader = CBORReader(bytes: buffer.baseAddress!, length: buffer.count)
            #expect(throws: WireDecodeError.self) {
                _ = try reader.readUUID()
            }
        }
        // Tag 37 followed by a non-16-byte string is not a UUID.
        [UInt8]([0xD8, 0x25, 0x41, 0x00]).withUnsafeBufferPointer { buffer in
            var reader = CBORReader(bytes: buffer.baseAddress!, length: buffer.count)
            #expect(throws: WireDecodeError.self) {
                _ = try reader.readUUID()
            }
        }
    }

    @Test
    func emptyInputIsRejected() {
        var dummy: UInt8 = 0
        withUnsafePointer(to: &dummy) { pointer in
            var reader = CBORReader(bytes: pointer, length: 0)
            #expect(throws: WireDecodeError.self) {
                try reader.skipItem()
            }
        }
    }
}

extension NestingDepthTests {
    private func failure(_ bytes: [UInt8], _ profile: WireProfile) -> ReasonTag? {
        bytes.withUnsafeBufferPointer { buffer in
            let reader = WireCodec(profile: profile).reader(bytes: buffer.baseAddress!, length: buffer.count)
            do throws(WireDecodeError) {
                try reader.validate()
                return nil
            } catch {
                return tag(error.reason)
            }
        }
    }

    @Test(arguments: [32, 33])
    func rootInclusiveNesting(levels: Int) {
        for arrays in [true, false] {
            for empty in [true, false] {
                let count = levels - 1
                let start = arrays ? "[" : #"{"a":"#
                let end = arrays ? "]" : "}"
                let leaf = empty ? (arrays ? "[]" : "{}") : "0"
                let wrappers = empty ? count - 1 : count
                let value = String(repeating: start, count: wrappers) + leaf + String(repeating: end, count: wrappers)
                let json = Array("{\"a\":\(value)}".utf8)
                let head: [UInt8] = arrays ? [0x81] : [0xA1, 0x61, 0x61]
                var cbor: [UInt8] = [0xA1, 0x61, 0x61]
                for _ in 0..<wrappers { cbor += head }
                cbor.append(empty ? (arrays ? 0x80 : 0xA0) : 0)
                #expect(failure(json, .coaty3JSON) == (levels == 32 ? nil : .invalidNesting))
                #expect(failure(cbor, .axoloty1CBOR) == (levels == 32 ? nil : .cborNestingTooDeep))
                #expect(skipReason(cbor) == (levels == 32 ? nil : .cborNestingTooDeep))
            }
        }
    }

    @Test(arguments: [24, 25])
    func onlyRootFieldsAreIndexed(count: Int) {
        let fields = (0..<count).map { "\"\(UnicodeScalar(97 + $0)!)\":0" }.joined(separator: ",")
        let cbor = singleKeyMapBytes(pairCount: count)
        let expected: ReasonTag? = count == 24 ? nil : .fieldIndexOverflow
        #expect(failure(Array("{\(fields)}".utf8), .coaty3JSON) == expected)
        #expect(failure(cbor, .axoloty1CBOR) == expected)
        #expect(failure(Array("{\"a\":{\(fields)}}".utf8), .coaty3JSON) == nil)
        #expect(failure([0xA1, 0x61, 0x61] + cbor, .axoloty1CBOR) == nil)
    }

    @Test(arguments: [32, 33])
    func tagsConsumeOneLevel(levels: Int) {
        let prefix: [UInt8] = [0xA1, 0x61, 0x61] + Array(repeating: 0x81, count: levels - 2)
        let uuid: [UInt8] = [0xD8, 37, 0x50] + Array(repeating: 0, count: 16)
        let expected: ReasonTag? = levels == 32 ? nil : .cborNestingTooDeep
        for tagged in [[0xC1, 0], uuid] {
            #expect(failure(prefix + tagged, .axoloty1CBOR) == expected)
            #expect(skipReason(prefix + tagged) == expected)
        }
    }

    @Test
    func scalarsNeedNoRemainingLevels() {
        #expect(skipReason([0], maximumDepth: 0) == nil)
        for item: [UInt8] in [[0x80], [0xA0], [0xC1, 0]] {
            #expect(skipReason(item, maximumDepth: 0) == .cborNestingTooDeep)
        }
        #expect(skipReason([0xA1, 0, 0xF6], maximumDepth: 1) == nil)
        #expect(skipReason([0xA1, 0x80, 0], maximumDepth: 1) == .cborNestingTooDeep)
        #expect(skipReason([0xC1, 0x80], maximumDepth: 1) == .cborNestingTooDeep)
    }

    @Test
    func standaloneReaderKeepsCustomDepthAndLargeBuffers() {
        let deep: [UInt8] = Array(repeating: 0x81, count: 32) + [0xA1, 0, 0]
        #expect(skipReason(deep, maximumDepth: 33) == nil)
        #expect(skipReason(deep, maximumDepth: 32) == .cborNestingTooDeep)

        // Place the second key just inside and just beyond the bitmap.
        for size in [2_042, 2_043] {
            let prefix: [UInt8] = [0xA2, 1, 0x59, 0x07, UInt8(size - 0x700)]
            let firstPair = prefix + Array(repeating: UInt8(0), count: size)
            #expect(skipReason(firstPair + [2, 0]) == nil)
            #expect(skipReason(firstPair + [1, 0]) == .cborDuplicateMapKey)
        }
    }

    @Test
    func duplicateDetectionIsLocalToEachMap() {
        // Each first value is another map. Rechecking it recursively for the
        // second key would double the work at every level.
        var value: [UInt8] = [0]
        for _ in 0..<31 { value = [0xA2, 1] + value + [0, 0] }
        #expect(skipReason([0xA2, 1] + value + [0, 0]) == nil)
        #expect(skipReason([0xA2, 1] + value + [1, 0]) == .cborDuplicateMapKey)
        #expect(skipReason([0xA2, 0x41, 1, 0, 0x41, 1, 0]) == .cborDuplicateMapKey)
        #expect(skipReason([0xA2, 0x41, 1, 0, 0x61, 1, 0]) == nil)

        var wide = singleKeyMapBytes(pairCount: 25)
        wide[wide.count - 2] = 0x61
        #expect(failure([0xA1, 0x61, 0x61] + wide, .axoloty1CBOR) == .cborDuplicateMapKey)
    }
}
