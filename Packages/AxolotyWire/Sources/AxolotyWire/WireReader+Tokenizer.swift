// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if canImport(_JSONCore)
import _JSONCore
#endif

    @usableFromInline struct WireFieldSlot {
        // Keep offsets as native indices. A content range only trims a JSON
        // quote or a CBOR head (at most nine bytes) from the encoded value.
        let key: Range<Int>
        let value: Range<Int>
        let kind: WireTokenKind
        private let prefixLength: UInt8
        private let suffixLength: UInt8

        init(key: Range<Int>, value: Range<Int>, content: Range<Int>, kind: WireTokenKind) {
            self.key = key
            self.value = value
            self.kind = kind
            prefixLength = UInt8(content.lowerBound - value.lowerBound)
            suffixLength = UInt8(value.upperBound - content.upperBound)
        }

        var content: Range<Int> {
            (value.lowerBound + Int(prefixLength))..<(value.upperBound - Int(suffixLength))
        }

        @usableFromInline static var empty: WireFieldSlot {
            WireFieldSlot(key: 0..<0, value: 0..<0, content: 0..<0, kind: .object)
        }
    }

    @usableFromInline struct WireFieldIndex {
        let decodesKeyEscapes: Bool

        init(decodesKeyEscapes: Bool = true) {
            self.decodesKeyEscapes = decodesKeyEscapes
        }

        var rootObject = false; var completeValue = false; var failure: WireDecodeError?; var count = 0
        // Contiguous storage; valid entries are 0..<count. The capacity must
        // equal WireBufferConfig.maxIndexedFields (24); a static property is not
        // accepted as an InlineArray value argument. `append` bounds against both
        // the configuration constant and the storage count to reject overflow
        // before indexing the array. The previous 24-tuple of optionals
        // plus its switch-tree accessors copied and zero-initialized roughly
        // 0.8 KB on every reader construction.
        var slots = InlineArray<24, WireFieldSlot>(repeating: .empty)

        // Each new key is compared with every earlier key. The limit stops keys
        // that are long and almost equal before they cost a multiple of the
        // frame size. 24 keys of 3,700 bytes always fit.
        private static var comparisonLimit: UInt32 { 1 << 20 }
        private var comparisonWork: UInt32 = 0

        func slot(_ n: Int) -> WireFieldSlot? {
            guard n >= 0 && n < count else { return nil }
            return slots[n]
        }

        func find(bytes: UnsafeRawPointer, key: StaticString) -> WireFieldSlot? {
            for n in 0..<count {
                let value = slots[n]
                if wireFieldKeyEquals(bytes: bytes, range: value.key, key: key, decodesEscapes: decodesKeyEscapes) {
                    return value
                }
            }
            return nil
        }

        mutating func append(_ value: WireFieldSlot, bytes: UnsafeBufferPointer<UInt8>) {
            guard validRanges(for: value, bytes: bytes) else {
                if failure == nil { failure = WireDecodeError(.unexpectedEndOfInput, byteOffset: bytes.count) }
                return
            }
            if let reason = rejectionReason(for: value, bytes: bytes) {
                if failure == nil { failure = WireDecodeError(reason, byteOffset: value.key.lowerBound) }
                return
            }
            guard count < WireBufferConfig.maxIndexedFields,
                  count < slots.count else {
                failure = WireDecodeError(.fieldIndexOverflow, byteOffset: value.key.lowerBound)
                return
            }
            slots[count] = value
            count += 1
        }

        private func validRanges(for value: WireFieldSlot, bytes: UnsafeBufferPointer<UInt8>) -> Bool {
            isBounded(value.key, bytes: bytes) && isBounded(value.value, bytes: bytes) && isBounded(value.content, bytes: bytes)
        }

        private mutating func rejectionReason(
            for value: WireFieldSlot, bytes: UnsafeBufferPointer<UInt8>
        ) -> WireDecodeError.Reason? {
            for n in 0..<count {
                let earlier = slots[n].key
                let cost = min(earlier.count, value.key.count)
                guard cost <= Int(Self.comparisonLimit - comparisonWork) else { return .payloadExceedsLimit }
                comparisonWork += UInt32(cost)
                if wireFieldKeysEqual(bytes: bytes, lhs: earlier, rhs: value.key, decodesEscapes: decodesKeyEscapes) {
                    return .duplicateField
                }
            }
            return nil
        }

        private func isBounded(_ range: Range<Int>, bytes: UnsafeBufferPointer<UInt8>) -> Bool {
            range.lowerBound >= 0 && range.lowerBound <= range.upperBound && range.upperBound <= bytes.count
        }
    }

#if canImport(_JSONCore)
// The pinned tokenizer recurses for containers and assumes an aligned
// base for strings. Drive containers iteratively, validate strings directly
// in the borrowed input, and feed only non-string scalars to _JSONCore.
// The caller's stack holds one closing delimiter per open container.
struct WireJSONScanner {
    let bytes: UnsafeBufferPointer<UInt8>
    let containers: UnsafeMutableBufferPointer<UInt8>
    // A scan either indexes the root fields or, for a value that a frame
    // nests, only checks the root keys.
    let index: UnsafeMutablePointer<WireFieldIndex>?
    let elements: UnsafeMutablePointer<WireArrayElements>?
    let keys: UnsafeMutablePointer<WireJSONKeyCheck>?
    private var depth = 0
    private var offset = 0
    private var key: Range<Int>?
    private var directStart = 0

    init(
        bytes: UnsafeBufferPointer<UInt8>,
        containers: UnsafeMutableBufferPointer<UInt8>,
        index: UnsafeMutablePointer<WireFieldIndex>?,
        elements: UnsafeMutablePointer<WireArrayElements>?,
        keys: UnsafeMutablePointer<WireJSONKeyCheck>? = nil
    ) {
        self.bytes = bytes
        self.containers = containers
        self.index = index
        self.elements = elements
        self.keys = keys
    }

    mutating func scan() throws(WireDecodeError) {
        try whitespace()
        index?.pointee.rootObject = bytes[offset] == 0x7B
        while true {
            if depth == 1 { directStart = offset }
            let first = bytes[offset]
            if first == 0x7B || first == 0x5B {
                guard depth < WireBufferConfig.maxCBORNestingDepth else {
                    throw WireDecodeError(.invalidNesting, byteOffset: offset)
                }
                let closing: UInt8 = first == 0x7B ? 0x7D : 0x5D
                containers[depth] = closing
                depth += 1
                offset += 1
                try whitespace()
                if bytes[offset] != closing {
                    try prepareMember()
                    continue
                }
                offset += 1
                depth -= 1
                try finishValue(first == 0x7B ? .object : .array)
            } else if first == 0x22 {
                try consumeString()
                try finishValue(.string)
            } else {
                let kind = try consumeScalar(first)
                try finishValue(kind)
            }
            while depth > 0 {
                try whitespace()
                if bytes[offset] == 0x2C {
                    offset += 1
                    try whitespace()
                    try prepareMember()
                    break
                }
                let closing = containers[depth - 1]
                guard bytes[offset] == closing else { throw unexpected() }
                offset += 1
                depth -= 1
                try finishValue(closing == 0x7D ? .object : .array)
            }
            if depth == 0 { break }
        }
        while offset < bytes.count && Self.isWhitespace(bytes[offset]) { offset += 1 }
        guard offset == bytes.count else { throw unexpected() }
        index?.pointee.completeValue = true
    }

    private mutating func prepareMember() throws(WireDecodeError) {
        guard containers[depth - 1] == 0x7D else { return }
        guard bytes[offset] == 0x22 else { throw unexpected() }
        let start = offset
        try consumeString()
        if depth == 1 { key = (start + 1)..<(offset - 1) }
        try whitespace()
        guard bytes[offset] == 0x3A else { throw unexpected() }
        offset += 1
        try whitespace()
    }

    private func finishValue(_ kind: WireTokenKind) throws(WireDecodeError) {
        guard depth == 1 else { return }
        let raw = directStart..<offset
        if let key {
            guard let index else {
                try keys?.pointee.check(key)
                return
            }
            let content = kind == .string ? (directStart + 1)..<(offset - 1) : raw
            index.pointee.append(WireFieldSlot(key: key, value: raw, content: content, kind: kind), bytes: bytes)
            if let failure = index.pointee.failure { throw failure }
        } else {
            try elements?.pointee.append(raw)
        }
    }

    private static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 32 || byte == 9 || byte == 10 || byte == 13
    }

    private mutating func whitespace() throws(WireDecodeError) {
        while offset < bytes.count && Self.isWhitespace(bytes[offset]) { offset += 1 }
        guard offset < bytes.count else { throw WireDecodeError(.unexpectedEndOfInput, byteOffset: offset) }
    }

    private func unexpected() -> WireDecodeError {
        let byte = bytes[offset]
        if byte == 0x7D || byte == 0x5D { return WireDecodeError(.invalidNesting, byteOffset: offset) }
        return WireDecodeError(.unexpectedToken(expected: "valid JSON", actual: byte), byteOffset: offset)
    }

    private mutating func consumeScalar(_ first: UInt8) throws(WireDecodeError) -> WireTokenKind {
        let kind: WireTokenKind
        switch first {
        case 0x74: kind = .trueValue
        case 0x66: kind = .falseValue
        case 0x6E: kind = .nullValue
        case 0x2D, 0x30...0x39: kind = .number
        default: throw unexpected()
        }
        let remaining = UnsafeBufferPointer(rebasing: bytes[offset...])
        var tokenizer = JSONTokenizer(bytes: remaining, destination: ScalarDestination())
        if tokenizer.scanValueResult() != nil { throw WireDecodeError(.invalidLiteral, byteOffset: offset) }
        let start = offset
        offset += tokenizer.currentOffset
        if kind == .number, let error = validateNumber(start..<offset) { throw error }
        return kind
    }

    // The scalar kind is known from its leading byte. Only the tokenizer's
    // consumed length and grammar errors are needed.
    private struct ScalarDestination: JSONTokenizerDestination {
        func arrayStartFound(_ token: JSONToken.ArrayStart) {}
        func arrayEndFound(_ token: JSONToken.ArrayEnd, context: ()) {}
        func objectStartFound(_ token: JSONToken.ObjectStart) {}
        func objectEndFound(_ token: JSONToken.ObjectEnd, context: ()) {}
        func stringFound(_ token: JSONToken.String) {}
        func numberFound(_ token: JSONToken.Number) {}
        func booleanTrueFound(_ token: JSONToken.BooleanTrue) {}
        func booleanFalseFound(_ token: JSONToken.BooleanFalse) {}
        func nullFound(_ token: JSONToken.Null) {}
    }

    private mutating func consumeString() throws(WireDecodeError) {
        offset += 1
        let end = bytes.count
        var cursor = offset
        while cursor < end {
            // Eight plain ASCII bytes are valid UTF-8 and need no escaping.
            // Do not assume alignment, even for a nested or sliced input.
            if end - cursor >= 8 {
                let word = UnsafeRawPointer(bytes.baseAddress!).loadUnaligned(fromByteOffset: cursor, as: UInt64.self)
                if Self.plainASCII(word) {
                    cursor += 8
                    continue
                }
            }
            let byte = bytes[cursor]
            if byte == 0x22 {
                offset = cursor + 1
                return
            }
            if byte == 0x5C {
                if let failure = validateEscape(at: &cursor, before: end) { throw failure }
            } else if byte < 0x20 {
                throw WireDecodeError(.invalidEscape, byteOffset: cursor)
            } else {
                guard let width = utf8Width(byte) else { throw WireDecodeError(.invalidUTF8, byteOffset: cursor) }
                if let failure = validateUTF8(at: cursor, width: width, before: end) { throw failure }
                cursor += width
            }
        }
        throw WireDecodeError(.unexpectedEndOfInput, byteOffset: end)
    }

    @inline(__always)
    private static func plainASCII(_ word: UInt64) -> Bool {
        let high: UInt64 = 0x8080_8080_8080_8080
        let ones: UInt64 = 0x0101_0101_0101_0101
        let quotes = word ^ 0x2222_2222_2222_2222
        let escapes = word ^ 0x5C5C_5C5C_5C5C_5C5C
        let special = word | (word &- 0x2020_2020_2020_2020)
            | ((quotes &- ones) & ~quotes) | ((escapes &- ones) & ~escapes)
        return special & high == 0
    }

    private func validateEscape(at offset: inout Int, before end: Int) -> WireDecodeError? {
        let escapeOffset = offset
        offset += 1
        guard offset < end else { return .init(.invalidEscape, byteOffset: escapeOffset) }
        if bytes[offset] == 0x75 { return validateUnicodeEscape(at: &offset, before: end, escapeOffset: escapeOffset) }
        switch bytes[offset] {
        case 0x22, 0x5C, 0x2F, 0x62, 0x66, 0x6E, 0x72, 0x74:
            offset += 1
            return nil
        default:
            return .init(.invalidEscape, byteOffset: offset)
        }
    }

    private func validateUnicodeEscape(
        at offset: inout Int, before end: Int, escapeOffset: Int
    ) -> WireDecodeError? {
        guard let high = unicodeEscape(at: offset, before: end) else {
            return .init(.invalidEscape, byteOffset: offset)
        }
        offset += 5
        if high >= 0xD800 && high <= 0xDBFF {
            guard end - offset > 5, bytes[offset] == 0x5C, bytes[offset + 1] == 0x75,
                  let low = unicodeEscape(at: offset + 1, before: end), low >= 0xDC00, low <= 0xDFFF
            else { return .init(.invalidEscape, byteOffset: escapeOffset) }
            offset += 6
        } else if high >= 0xDC00 && high <= 0xDFFF {
            return .init(.invalidEscape, byteOffset: escapeOffset)
        }
        return nil
    }

    private func utf8Width(_ byte: UInt8) -> Int? {
        switch byte {
        case 0..<0x80: return 1
        case 0xC2...0xDF: return 2
        case 0xE0...0xEF: return 3
        case 0xF0...0xF4: return 4
        default: return nil
        }
    }

    private func validateUTF8(at offset: Int, width: Int, before end: Int) -> WireDecodeError? {
        guard width <= end - offset else { return .init(.invalidUTF8, byteOffset: offset) }
        if width > 1 {
            let second = bytes[offset + 1]
            guard validUTF8Boundary(bytes[offset], second: second) else {
                return .init(.invalidUTF8, byteOffset: offset)
            }
            for continuation in 1..<width where bytes[offset + continuation] < 0x80 || bytes[offset + continuation] > 0xBF {
                return .init(.invalidUTF8, byteOffset: offset + continuation)
            }
        }
        return nil
    }

    private func validUTF8Boundary(_ first: UInt8, second: UInt8) -> Bool {
        !((first == 0xE0 && second < 0xA0) || (first == 0xED && second > 0x9F) ||
          (first == 0xF0 && second < 0x90) || (first == 0xF4 && second > 0x8F))
    }

    func unicodeEscape(at offset: Int, before end: Int) -> Int? {
        guard end - offset > 4 else { return nil }
        var value = 0
        for digitOffset in 1...4 {
            let byte = bytes[offset + digitOffset]
            let digit: Int
            if byte >= 48 && byte <= 57 { digit = Int(byte - 48) }
            else if byte >= 65 && byte <= 70 { digit = Int(byte - 55) }
            else if byte >= 97 && byte <= 102 { digit = Int(byte - 87) }
            else { return nil }
            value = value * 16 + digit
        }
        return value
    }

    func validateNumber(_ range: Range<Int>) -> WireDecodeError? {
        var offset = range.lowerBound
        if bytes[offset] == 0x2D { offset += 1 }
        guard offset < range.upperBound else { return .init(.invalidNumber, byteOffset: range.lowerBound) }
        if let failure = validateIntegerPart(&offset, range: range) { return failure }
        if offset < range.upperBound, bytes[offset] == 0x2E,
           let failure = validateFraction(&offset, range: range) { return failure }
        if offset < range.upperBound, bytes[offset] == 0x65 || (offset < range.upperBound && bytes[offset] == 0x45),
           let failure = validateExponent(&offset, range: range) { return failure }
        return offset == range.upperBound ? nil : .init(.invalidNumber, byteOffset: offset)
    }

    private func validateIntegerPart(_ offset: inout Int, range: Range<Int>) -> WireDecodeError? {
        if bytes[offset] == 0x30 {
            offset += 1
            if offset < range.upperBound, bytes[offset] >= 0x30 && bytes[offset] <= 0x39 {
                return .init(.invalidNumber, byteOffset: offset)
            }
        } else {
            guard bytes[offset] >= 0x31 && bytes[offset] <= 0x39 else {
                return .init(.invalidNumber, byteOffset: offset)
            }
            consumeDigits(&offset, range: range)
        }
        return nil
    }

    private func validateFraction(_ offset: inout Int, range: Range<Int>) -> WireDecodeError? {
        offset += 1
        guard offset < range.upperBound, bytes[offset] >= 0x30 && bytes[offset] <= 0x39 else {
            return .init(.invalidNumber, byteOffset: offset)
        }
        consumeDigits(&offset, range: range)
        return nil
    }

    private func validateExponent(_ offset: inout Int, range: Range<Int>) -> WireDecodeError? {
        offset += 1
        if offset < range.upperBound && (bytes[offset] == 0x2B || bytes[offset] == 0x2D) { offset += 1 }
        guard offset < range.upperBound, bytes[offset] >= 0x30 && bytes[offset] <= 0x39 else {
            return .init(.invalidNumber, byteOffset: offset)
        }
        consumeDigits(&offset, range: range)
        return nil
    }

    private func consumeDigits(_ offset: inout Int, range: Range<Int>) {
        while offset < range.upperBound && bytes[offset] >= 0x30 && bytes[offset] <= 0x39 { offset += 1 }
    }

}
#endif
