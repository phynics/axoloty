// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if canImport(_JSONCore)
import _JSONCore
#endif

/// The token kind of one field visited in a JSON object.
public enum WireObjectFieldKind: UInt8, Sendable {
    /// Object value.
    case object
    /// Array value.
    case array
    /// String value.
    case string
    /// Number value.
    case number
    /// Boolean true.
    case trueValue
    /// Boolean false.
    case falseValue
    /// Null value.
    case null
    /// A CBOR byte string. Produced only by the `axoloty/1` engine.
    case byteString
    /// A tagged CBOR item, for example a tag-37 UUID. Produced only by the
    /// `axoloty/1` engine.
    case tag
}

/// A borrowed top-level object field produced by ``WireReader/withObjectFields(_:)``.
public struct WireObjectField: ~Copyable, ~Sendable {
    @usableFromInline let bytes: UnsafeRawPointer
    let decodesKeyEscapes: Bool
    /// The encoded key content range, excluding JSON quotes.
    public let keyRange: Range<Int>
    /// The complete value range, including container delimiters or quotes.
    public let valueRange: Range<Int>
    /// The lexical value kind.
    public let kind: WireObjectFieldKind

    /// Compares the field name with a static key. JSON escapes are
    /// interpreted and CBOR text keys are compared byte for byte.
    public borrowing func keyEquals(_ key: StaticString) -> Bool {
        wireFieldKeyEquals(bytes: bytes, range: keyRange, key: key, decodesEscapes: decodesKeyEscapes)
    }

    /// Borrows the decoded key content for the duration of `body`.
    public borrowing func withKey(_ body: (ByteSlice) -> Void) {
        body(ByteSlice(bytes: bytes.advanced(by: keyRange.lowerBound).assumingMemoryBound(to: UInt8.self), length: keyRange.count))
    }

    #if canImport(_JSONCore)
    /// Borrows decoded key bytes as a noncopyable scoped view.
    public borrowing func withBorrowedKey(_ body: (borrowing WireValueView) -> Void) {
        body(WireValueView(
            bytes: bytes.advanced(by: keyRange.lowerBound),
            length: keyRange.count, maximumPayloadBytes: keyRange.count
        ))
    }
    #endif

    /// Borrows the complete encoded value for the duration of `body`.
    public borrowing func withValue(_ body: (ByteSlice) -> Void) {
        body(ByteSlice(bytes: bytes.advanced(by: valueRange.lowerBound).assumingMemoryBound(to: UInt8.self), length: valueRange.count))
    }

    #if canImport(_JSONCore)
    /// Borrows the complete encoded field value as a noncopyable scoped view.
    public borrowing func withBorrowedValue(_ body: (borrowing WireValueView) -> Void) {
        body(WireValueView(
            bytes: bytes.advanced(by: valueRange.lowerBound),
            length: valueRange.count, maximumPayloadBytes: valueRange.count
        ))
    }
    #endif
}

/// The lexical kind retained for an indexed wire value.
///
/// The first seven cases are produced by the JSON tokenizer. The CBOR
/// engine additionally produces ``byteString`` and ``tag`` for the CBOR-only
/// lexical kinds.
@usableFromInline enum WireTokenKind: UInt8 {
    case object, array, string, number, trueValue, falseValue, nullValue
    case byteString, tag
}

struct WireKeyCursor {
    private let bytes: UnsafeRawPointer
    private let end: Int
    private let decodesEscapes: Bool
    private var offset: Int
    private(set) var isValid = true

    init(bytes: UnsafeRawPointer, range: Range<Int>, decodesEscapes: Bool) {
        self.bytes = bytes
        self.offset = range.lowerBound
        self.end = range.upperBound
        self.decodesEscapes = decodesEscapes
    }

    init(key: StaticString) {
        self.init(
            bytes: UnsafeRawPointer(key.utf8Start),
            range: 0..<key.utf8CodeUnitCount,
            decodesEscapes: false
        )
    }

    // Validate encoded string content without allocating a quoted copy.
    mutating func consumeStringContent() -> Bool {
        while offset < end {
            let byte = loadByte(at: offset)
            guard byte >= 0x20, byte != 0x22, nextScalar() != nil else { return false }
        }
        return isValid
    }

    mutating func nextScalar() -> UInt32? {
        guard isValid, offset < end else { return nil }
        let firstByte = loadByte(at: offset)
        if decodesEscapes && firstByte == 0x5C { return escapedScalar() }
        if firstByte < 0x80 {
            offset += 1
            return UInt32(firstByte)
        }
        return utf8Scalar(firstByte: firstByte)
    }

    private mutating func utf8Scalar(firstByte: UInt8) -> UInt32? {
        guard let width = utf8Width(firstByte), width <= end - offset else { return invalidate() }
        let second = loadByte(at: offset + 1)
        guard second >= 0x80 && second <= 0xBF else { return invalidate() }
        guard !((firstByte == 0xE0 && second < 0xA0) || (firstByte == 0xED && second > 0x9F) ||
                 (firstByte == 0xF0 && second < 0x90) || (firstByte == 0xF4 && second > 0x8F)) else {
            return invalidate()
        }
        if width > 2 {
            for continuation in 2..<width {
                let byte = loadByte(at: offset + continuation)
                guard byte >= 0x80 && byte <= 0xBF else { return invalidate() }
            }
        }
        let scalar = utf8ScalarValue(firstByte: firstByte, second: second, width: width)
        offset += width
        return scalar
    }

    private func utf8Width(_ byte: UInt8) -> Int? {
        switch byte {
        case 0xC2...0xDF: return 2
        case 0xE0...0xEF: return 3
        case 0xF0...0xF4: return 4
        default: return nil
        }
    }

    private func utf8ScalarValue(firstByte: UInt8, second: UInt8, width: Int) -> UInt32 {
        switch width {
        case 2: return (UInt32(firstByte & 0x1F) << 6) | UInt32(second & 0x3F)
        case 3:
            return (UInt32(firstByte & 0x0F) << 12) | (UInt32(second & 0x3F) << 6) |
                UInt32(loadByte(at: offset + 2) & 0x3F)
        case 4:
            return (UInt32(firstByte & 0x07) << 18) | (UInt32(second & 0x3F) << 12) |
                (UInt32(loadByte(at: offset + 2) & 0x3F) << 6) | UInt32(loadByte(at: offset + 3) & 0x3F)
        default: return 0
        }
    }

    private mutating func escapedScalar() -> UInt32? {
        guard end - offset >= 2 else { return invalidate() }
        let marker = loadByte(at: offset + 1)
        if marker == 0x75 { return unicodeEscapedScalar() }
        guard let scalar = simpleEscapeScalar(marker) else { return invalidate() }
        offset += 2
        return scalar
    }

    private func simpleEscapeScalar(_ marker: UInt8) -> UInt32? {
        switch marker {
        case 0x22: return 0x22
        case 0x5C: return 0x5C
        case 0x2F: return 0x2F
        case 0x62: return 0x08
        case 0x66: return 0x0C
        case 0x6E: return 0x0A
        case 0x72: return 0x0D
        case 0x74: return 0x09
        default: return nil
        }
    }

    private mutating func unicodeEscapedScalar() -> UInt32? {
        guard end - offset >= 6, let high = unicodeEscape(at: offset + 2) else { return invalidate() }
        offset += 6
        if high >= 0xD800 && high <= 0xDBFF { return surrogatePairScalar(high) }
        guard high < 0xD800 || high > 0xDFFF else { return invalidate() }
        return high
    }

    private mutating func surrogatePairScalar(_ high: UInt32) -> UInt32? {
        guard end - offset >= 6, loadByte(at: offset) == 0x5C, loadByte(at: offset + 1) == 0x75,
              let low = unicodeEscape(at: offset + 2), low >= 0xDC00, low <= 0xDFFF
        else { return invalidate() }
        offset += 6
        return 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00)
    }

    private func unicodeEscape(at offset: Int) -> UInt32? {
        guard offset >= 0, offset <= end, end - offset >= 4 else { return nil }
        var value: UInt32 = 0
        for digitOffset in 0..<4 {
            let digitByte = loadByte(at: offset + digitOffset)
            let digit: UInt32
            if digitByte >= 48 && digitByte <= 57 { digit = UInt32(digitByte - 48) }
            else if digitByte >= 65 && digitByte <= 70 { digit = UInt32(digitByte - 55) }
            else if digitByte >= 97 && digitByte <= 102 { digit = UInt32(digitByte - 87) }
            else { return nil }
            value = value * 16 + digit
        }
        return value
    }

    @inline(__always) private func loadByte(at offset: Int) -> UInt8 {
        let span = unsafe RawSpan(
            _unsafeBytes: UnsafeRawBufferPointer(start: bytes, count: end)
        )
        return span.load(fromByteOffset: offset, as: UInt8.self)
    }

    private mutating func invalidate() -> UInt32? {
        isValid = false
        offset = end
        return nil
    }
}

func wireSemanticKeysEqual(_ lhs: inout WireKeyCursor, _ rhs: inout WireKeyCursor) -> Bool {
    while true {
        let left = lhs.nextScalar()
        let right = rhs.nextScalar()
        if left == nil || right == nil { return left == nil && right == nil && lhs.isValid && rhs.isValid }
        if left != right { return false }
    }
}

func wireFieldKeyEquals(
    bytes: UnsafeRawPointer, range: Range<Int>, key: StaticString, decodesEscapes: Bool
) -> Bool {
    if !decodesEscapes {
        return ByteSlice(pointer: bytes.advanced(by: range.lowerBound), length: range.count).equals(key)
    }
    var field = WireKeyCursor(bytes: bytes, range: range, decodesEscapes: true)
    var requested = WireKeyCursor(key: key)
    return wireSemanticKeysEqual(&field, &requested)
}

func wireFieldKeysEqual(
    bytes: UnsafeBufferPointer<UInt8>, lhs: Range<Int>, rhs: Range<Int>, decodesEscapes: Bool
) -> Bool {
    guard let baseAddress = bytes.baseAddress else { return false }
    if !decodesEscapes {
        guard lhs.count == rhs.count else { return false }
        for offset in 0..<lhs.count where bytes[lhs.lowerBound + offset] != bytes[rhs.lowerBound + offset] {
            return false
        }
        return true
    }
    var first = WireKeyCursor(bytes: UnsafeRawPointer(baseAddress), range: lhs, decodesEscapes: true)
    var second = WireKeyCursor(bytes: UnsafeRawPointer(baseAddress), range: rhs, decodesEscapes: true)
    return wireSemanticKeysEqual(&first, &second)
}

/// A format-neutral Foundation-free reader which indexes once into bounded
/// borrowed slots.
///
/// The default engine tokenizes JSON in place; a reader constructed
/// through ``WireCodec`` with ``WireProfile/axoloty1CBOR`` instead indexes one
/// deterministic CBOR map. Both engines fill the same bounded field index and
/// serve the same accessor names, so every wire DTO decodes both profiles
/// from one implementation.
public struct WireReader: ~Sendable {
    @usableFromInline let bytes: UnsafeRawPointer
    public let length: Int
    @usableFromInline var index: WireFieldIndex
    @usableFromInline let isCBOR: Bool

    // Retain the normal reader contract: construction records failure and
    // validate() reports it through WireDecodeError before any field is read.
    init(bytes: UnsafePointer<UInt8>, length: Int, failure: WireDecodeError) {
        self.bytes = UnsafeRawPointer(bytes)
        self.length = max(0, length)
        self.isCBOR = false
        self.index = WireFieldIndex()
        self.index.failure = failure
    }

    #if canImport(_JSONCore)
    /// Creates a JSON reader with the legacy frame bound.
    ///
    /// - Parameters:
    ///   - bytes: Borrowed input kept alive through the last read.
    ///   - length: Number of valid bytes.
    public init(bytes: UnsafePointer<UInt8>, length: Int) {
        self.init(bytes: bytes, length: length, maximumPayloadBytes: WireBufferConfig.maxPayloadSize)
    }

    init(
        bytes: UnsafePointer<UInt8>, length: Int, maximumPayloadBytes: Int,
        elements: UnsafeMutablePointer<WireArrayElements>? = nil
    ) {
        var workspace = InlineWireParserWorkspace<32>()
        self.init(bytes: bytes, length: length, maximumPayloadBytes: maximumPayloadBytes,
                  workspace: &workspace, elements: elements)
    }

    /// Creates a JSON reader with caller-owned container storage.
    ///
    /// - Parameters:
    ///   - bytes: Borrowed input kept alive through the last read.
    ///   - length: Number of valid bytes within the legacy frame bound.
    ///   - workspace: Scratch for one closing delimiter per nesting level.
    public init<Workspace: WireParserWorkspace & ~Copyable>(
        bytes: UnsafePointer<UInt8>, length: Int, workspace: inout Workspace
    ) {
        self.init(bytes: bytes, length: length, maximumPayloadBytes: WireBufferConfig.maxPayloadSize,
                  workspace: &workspace)
    }

    init<Workspace: WireParserWorkspace & ~Copyable>(
        bytes: UnsafePointer<UInt8>, length: Int, maximumPayloadBytes: Int, workspace: inout Workspace,
        elements: UnsafeMutablePointer<WireArrayElements>? = nil
    ) {
        self.bytes = UnsafeRawPointer(bytes)
        self.length = max(0, length)
        self.isCBOR = false
        self.index = WireFieldIndex()
        guard length >= 0, length <= maximumPayloadBytes else {
            index.failure = WireDecodeError(.payloadExceedsLimit, byteOffset: self.length)
            return
        }
        let required = WireBufferConfig.maxCBORNestingDepth
        guard workspace.capacity >= required else {
            index.failure = WireDecodeError(.workspaceExceedsLimit, byteOffset: workspace.capacity)
            return
        }
        workspace.withStorage { storage in
            guard storage.count >= required else {
                index.failure = WireDecodeError(.workspaceExceedsLimit, byteOffset: storage.count)
                return
            }
            withUnsafeMutablePointer(to: &index) { destination in
                var scanner = WireJSONScanner(
                    bytes: UnsafeBufferPointer(start: bytes, count: length),
                    containers: storage, index: destination, elements: elements
                )
                do throws(WireDecodeError) {
                    try scanner.scan()
                } catch {
                    destination.pointee.failure = error
                }
            }
        }
    }
    #endif

    /// Creates a reader over a borrowed CBOR map payload (`axoloty/1` engine).
    ///
    /// The top-level map is indexed once into bounded borrowed slots, mirroring
    /// the JSON tokenizer, so every accessor call is allocation-free and
    /// independent of call order. No tokenizer scratch storage is needed: the
    /// walk reads the caller's buffer in place.
    ///
    /// - Parameters:
    ///   - bytes: Pointer to the borrowed CBOR payload bytes.
    ///   - length: Number of valid payload bytes.
    @usableFromInline
    init(cborBytes: UnsafePointer<UInt8>, length: Int, maximumPayloadBytes: Int = WireBufferConfig.maxPayloadSize) {
        let clamped = max(0, length)
        self.bytes = UnsafeRawPointer(cborBytes)
        self.length = clamped
        self.isCBOR = true
        self.index = WireFieldIndex(decodesKeyEscapes: false)
        guard length >= 0, length <= maximumPayloadBytes else {
            index.failure = WireDecodeError(.payloadExceedsLimit, byteOffset: clamped)
            return
        }
        withUnsafeMutablePointer(to: &self.index) { indexPointer in
            Self.fillCBORIndex(indexPointer, bytes: UnsafeRawPointer(cborBytes), length: clamped,
                               maximumPayloadBytes: maximumPayloadBytes)
        }
    }

    /// Builds the borrowed field index for one CBOR map payload.
    ///
    /// The walk mirrors the JSON tokenizer: the top-level map is indexed once
    /// into bounded slots, text keys are compared bytewise, duplicate keys are
    /// rejected, and trailing bytes after the map are a decode failure.
    private static func fillCBORIndex(
        _ index: UnsafeMutablePointer<WireFieldIndex>,
        bytes: UnsafeRawPointer,
        length: Int,
        maximumPayloadBytes: Int
    ) {
        let buffer = UnsafeBufferPointer(
            start: bytes.assumingMemoryBound(to: UInt8.self), count: length
        )
        var reader = CBORReader(
            bytes: buffer.baseAddress ?? UnsafePointer(bitPattern: 1)!,
            length: length, maximumStringLength: maximumPayloadBytes
        )
        do throws(WireDecodeError) {
            let pairCount = try reader.readMapHeader()
            index.pointee.rootObject = true
            var rescanWork = 0
            for _ in 0..<pairCount {
                let keyRange = try reader.readTextKeyRange()
                let item = try reader.readIndexedItem(rescanWork: &rescanWork)
                index.pointee.append(
                    WireFieldSlot(key: keyRange, value: item.value, content: item.content, kind: item.kind),
                    bytes: buffer
                )
                if index.pointee.failure != nil { return }
            }
            guard reader.isAtEnd else {
                throw WireDecodeError(
                    .unexpectedToken(expected: "end of input", actual: reader.bytes[reader.offset]),
                    byteOffset: reader.offset
                )
            }
        } catch {
            if index.pointee.failure == nil { index.pointee.failure = error }
        }
    }

    /// Validates that the complete input is one object of the active profile's format.
    public func validate() throws(WireDecodeError) {
        if let failure = index.failure { throw failure }
        guard index.rootObject else { throw WireDecodeError(.typeMismatch(expected: "object")) }
    }

    /// Visits every top-level field using the same bounded tokenizer as all
    /// other wire reads. JSON field names are compared after decoding escapes.
    /// CBOR field names are compared byte for byte.
    /// The current portable index accepts at most 24 top-level fields;
    /// exceeding that bound throws ``WireDecodeError/Reason/fieldIndexOverflow``.
    public func withObjectFields(_ body: (borrowing WireObjectField) -> Void) throws(WireDecodeError) {
        try validate()
        for index in 0..<self.index.count {
            guard let slot = self.index.slot(index),
                  let kind = WireObjectFieldKind(rawValue: slot.kind.rawValue) else {
                throw WireDecodeError(.unexpectedEndOfInput, byteOffset: length)
            }
            body(WireObjectField(
                bytes: bytes,
                decodesKeyEscapes: !isCBOR,
                keyRange: slot.key,
                valueRange: slot.value,
                kind: kind
            ))
        }
    }

    #if canImport(_JSONCore)
    /// Returns whether the complete input is one JSON value, including scalars.
    public static func isValidJSONValue(_ bytes: ByteSlice) -> Bool {
        isValidJSONValue(bytes, maximumPayloadBytes: WireBufferConfig.maxPayloadSize)
    }

    /// Validates a complete JSON value under a caller-selected bound.
    ///
    /// - Parameters:
    ///   - bytes: Borrowed JSON input, including scalars.
    ///   - maximumPayloadBytes: Maximum encoded length in bytes.
    /// - Returns: Whether the entire input is a valid value within the bound.
    @_spi(AxolotyRuntimeAdapter) public static func isValidJSONValue(_ bytes: ByteSlice, maximumPayloadBytes: Int) -> Bool {
        guard bytes.length > 0, bytes.length <= maximumPayloadBytes else { return false }
        let reader = WireReader(bytes: bytes.pointer.assumingMemoryBound(to: UInt8.self),
                                length: bytes.length, maximumPayloadBytes: maximumPayloadBytes)
        return reader.index.failure == nil && reader.index.completeValue
    }
    #endif

    /// Returns the complete raw JSON value for a top-level key.
    public func readField(_ key: StaticString) -> ByteSlice? {
        guard index.failure == nil, let range = index.find(bytes: bytes, key: key) else { return nil }
        return slice(range.value)
    }

    /// Returns string content without quotes. The returned bytes retain JSON
    /// escape sequences and must be treated as encoded string content.
    public func readString(_ key: StaticString) -> ByteSlice? {
        guard index.failure == nil, let slot = index.find(bytes: bytes, key: key), slot.kind == .string else { return nil }
        return slice(slot.content)
    }

    /// Reads a canonical JSON UUID string, or a CBOR UUID item.
    ///
    /// The JSON engine reads a canonical 36-byte hyphenated string. The CBOR
    /// engine reads a tag-37 16-byte byte string or the canonical text form.
    public func readUUID(_ key: StaticString) -> UUID16? {
        if isCBOR {
            guard index.failure == nil,
                  let slot = index.find(bytes: bytes, key: key),
                  let value = slice(slot.value) else { return nil }
            return value.withBytes { pointer, count -> UUID16? in
                var reader = CBORReader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: count, maximumStringLength: count)
                return try? reader.readUUID()
            }
        }
        return readString(key).flatMap(UUID16.init(parsing:))
    }

    /// Reads an integer, rejecting other token kinds and overflow.
    ///
    /// The JSON engine parses ASCII digits. The CBOR engine decodes a
    /// minimally encoded integer item; floating-point and tagged values are
    /// rejected.
    public func readInt(_ key: StaticString) -> Int? {
        readInteger(key, as: Int.self)
    }

    func readInteger<T: FixedWidthInteger & SignedInteger>(_ key: StaticString, as: T.Type) -> T? {
        guard index.failure == nil, let slot = index.find(bytes: bytes, key: key), slot.kind == .number,
              let value = slice(slot.value) else { return nil }
        if isCBOR {
            return value.withBytes { pointer, count -> T? in
                var reader = CBORReader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: count, maximumStringLength: count)
                guard let decoded = try? reader.readInteger() else { return nil }
                return T(exactly: decoded)
            }
        }
        var result: T = 0; var negative = false; var offset = 0
        if value.byte(at: 0) == 0x2D { negative = true; offset = 1 }
        let first = offset
        while offset < value.length {
            guard let byte = value.byte(at: offset), byte >= 48 && byte <= 57 else { return nil }
            let (product, productOverflow) = result.multipliedReportingOverflow(by: 10)
            let (next, digitOverflow) = negative ? product.subtractingReportingOverflow(T(byte - 48)) : product.addingReportingOverflow(T(byte - 48))
            guard !productOverflow && !digitOverflow else { return nil }
            result = next; offset += 1
        }
        return offset == first ? nil : result
    }

    /// Reads a JSON boolean, rejecting other token kinds.
    public func readBool(_ key: StaticString) -> Bool? {
        guard index.failure == nil, let slot = index.find(bytes: bytes, key: key) else { return nil }
        if slot.kind == .trueValue { return true }; if slot.kind == .falseValue { return false }; return nil
    }

    /// Returns the lexical kind of a top-level field, or `nil` when the field
    /// is absent.
    ///
    /// The typed accessors return `nil` both for an absent field and for a
    /// present field of another kind. A DTO that distinguishes "absent" from
    /// "present but wrong kind" checks this first.
    @inline(__always)
    func fieldKind(_ key: StaticString) -> WireObjectFieldKind? {
        guard index.failure == nil, let slot = index.find(bytes: bytes, key: key) else { return nil }
        return WireObjectFieldKind(rawValue: slot.kind.rawValue)
    }

    /// Reads a floating-point value, widening every CBOR width to `Double`.
    ///
    /// Floating point is a `axoloty/1`-only lexical kind. The CBOR engine
    /// accepts half-, single-, and double-precision items and rejects an
    /// integer item. The JSON engine has no floating-point token distinct from
    /// a number, so it returns `nil`.
    ///
    /// - Parameter key: The field to read.
    /// - Returns: The decoded value, or `nil` when the field is absent, is not
    ///   a CBOR floating-point item, or the reader indexes JSON.
    public func readFloat(_ key: StaticString) -> Double? {
        guard isCBOR, index.failure == nil,
              let slot = index.find(bytes: bytes, key: key), slot.kind == .number,
              let value = slice(slot.value) else { return nil }
        return value.withBytes { pointer, count -> Double? in
            var reader = CBORReader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: count, maximumStringLength: count)
            guard let decoded = try? reader.readFloat() else { return nil }
            return reader.isAtEnd ? decoded : nil
        }
    }

    /// Reads a byte-string value (the CBOR major type 2 payload).
    ///
    /// Byte strings are a `axoloty/1`-only lexical kind. The returned bytes
    /// borrow the caller's buffer and carry no encoding header. The JSON engine
    /// has no byte-string token, so it returns `nil`.
    ///
    /// - Parameter key: The field to read.
    /// - Returns: The borrowed payload, or `nil` when the field is absent, is
    ///   not a CBOR byte string, or the reader indexes JSON. An empty byte
    ///   string yields ``ByteSlice/empty`` rather than `nil`.
    public func readByteString(_ key: StaticString) -> ByteSlice? {
        guard isCBOR, index.failure == nil,
              let slot = index.find(bytes: bytes, key: key), slot.kind == .byteString else { return nil }
        return slice(slot.content)
    }

    /// Reads the semantic-tag number of a tagged item.
    ///
    /// Tags are a `axoloty/1`-only lexical kind, and the CBOR engine admits
    /// only the tags its ``CBORTagPolicy`` allows. The returned value is the tag
    /// number, not the tagged item; read the item by its own accessor or use
    /// ``readUUID(_:)`` for a tag-37 UUID. The JSON engine has no tag token, so
    /// it returns `nil`.
    ///
    /// - Parameter key: The field to read.
    /// - Returns: The tag number, or `nil` when the field is absent, is not a
    ///   tagged CBOR item, or the reader indexes JSON.
    public func readTag(_ key: StaticString) -> UInt64? {
        guard isCBOR, index.failure == nil,
              let slot = index.find(bytes: bytes, key: key), slot.kind == .tag,
              let value = slice(slot.value) else { return nil }
        return value.withBytes { pointer, count -> UInt64? in
            var reader = CBORReader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: count, maximumStringLength: count)
            return try? reader.readTag()
        }
    }

    /// Visits every UUID element of an array field.
    ///
    /// The JSON engine reads an array of canonical hyphenated UUID strings.
    /// The CBOR engine reads an array of UUID items (tag-37 byte string or
    /// canonical text form). An absent field, a non-array field, or a malformed
    /// element is a structured decode failure.
    ///
    /// - Parameters:
    ///   - key: The array field to read.
    ///   - body: A synchronous visitor receiving each decoded UUID.
    /// - Throws: ``WireDecodeError`` when the field is missing, is not an
    ///   array, or holds a non-UUID element.
    public func readUUIDElements(
        _ key: StaticString,
        _ body: (UUID16) throws(WireDecodeError) -> Void
    ) throws(WireDecodeError) {
        try visitIdentifierElements(key, allowOpaque: false) { (identifier: UUID16?) throws(WireDecodeError) in
            if let identifier { try body(identifier) }
        }
    }

    /// Visits every identifier element of an array field the way CoatyJS
    /// accepts it: each element is a non-empty string, whether or not the
    /// string is a UUID.
    ///
    /// The visitor receives the decoded ``UUID16`` when the element is a UUID
    /// and `nil` for any other non-empty string. An empty array is valid. An
    /// absent field, a non-array field, an empty string, or a non-string
    /// element is a structured decode failure, as in CoatyJS
    /// `CoreTypes.isStringArray`. The CBOR engine also accepts a tag-37 UUID
    /// item.
    ///
    /// - Parameters:
    ///   - key: The array field to read.
    ///   - body: A synchronous visitor receiving each element's UUID, or `nil`.
    /// - Throws: ``WireDecodeError`` when the field is missing, is not an
    ///   array, or holds an empty or non-string element.
    @_spi(AxolotyProtocol)
    public func readIdentifierElements(
        _ key: StaticString,
        _ body: (UUID16?) throws(WireDecodeError) -> Void
    ) throws(WireDecodeError) {
        try visitIdentifierElements(key, allowOpaque: true, body)
    }

    /// Visits borrowed string contents in an indexed array, in wire order.
    ///
    /// - Parameters:
    ///   - key: The array field of this validated object.
    ///   - maximumCount: The largest accepted element count.
    ///   - body: A synchronous visitor. Discard provisional results on failure.
    /// - Returns: Whether the entire field is an array of at most the given
    ///   number of strings. No array index or decoded string copy is built.
    @_spi(AxolotyProtocol)
    public borrowing func visitStringArray(
        _ key: StaticString, maximumCount: Int, _ body: (WireStringContent) -> Void
    ) -> Bool {
        guard maximumCount >= 0, index.failure == nil, let slot = index.find(bytes: bytes, key: key),
              slot.kind == .array, let value = slice(slot.value) else { return false }
        let start = value.pointer.assumingMemoryBound(to: UInt8.self)
        if isCBOR {
            var reader = CBORReader(bytes: start, length: value.length, maximumStringLength: value.length)
            guard let count = try? reader.readArrayHeader(), count <= maximumCount else { return false }
            for _ in 0..<count {
                guard let content = try? reader.readTextString() else { return false }
                body(WireStringContent(content: content, isCBOR: true))
            }
            return reader.isAtEnd
        }
        #if canImport(_JSONCore)
        var cursor = WireJSONFieldCursor(bytes: UnsafeBufferPointer(start: start, count: value.length))
        return cursor.visitStrings(maximumCount: maximumCount) { body(WireStringContent(content: $0, isCBOR: false)) }
        #else
        return false
        #endif
    }

    private func visitIdentifierElements(
        _ key: StaticString,
        allowOpaque: Bool,
        _ body: (UUID16?) throws(WireDecodeError) -> Void
    ) throws(WireDecodeError) {
        guard index.failure == nil, let slot = index.find(bytes: bytes, key: key) else {
            throw WireDecodeError(.missingField, field: key)
        }
        guard let value = slice(slot.value) else {
            throw WireDecodeError(.unexpectedEndOfInput, byteOffset: length)
        }
        guard slot.kind == .array else {
            throw WireDecodeError(.typeMismatch(expected: "array"), field: key)
        }
        if isCBOR {
            var elementFailure: WireDecodeError?
            value.withBytes { pointer, count in
                var reader = CBORReader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: count, maximumStringLength: count)
                do throws(WireDecodeError) {
                    let elementCount = try reader.readArrayHeader()
                    for _ in 0..<elementCount {
                        if allowOpaque, let first = reader.peekMajorType, first == 3 {
                            let text = try reader.readTextString()
                            guard text.length > 0 else {
                                throw WireDecodeError(.typeMismatch(expected: "non-empty string"), field: key)
                            }
                            try body(UUID16(parsing: text))
                        } else {
                            try body(try reader.readUUID())
                        }
                    }
                    guard reader.isAtEnd else {
                        throw WireDecodeError(.typeMismatch(expected: "uuid array"), field: key)
                    }
                } catch {
                    elementFailure = error
                }
            }
            if let elementFailure { throw elementFailure }
            return
        }
        #if canImport(_JSONCore)
        var failure: WireDecodeError?
        do throws(WireDecodeError) {
            try WireValueReader(value, maximumPayloadBytes: length).withArrayElements { element in
                guard element.wireValueKind == .string, element.length >= (allowOpaque ? 3 : 2) else {
                    if failure == nil {
                        failure = WireDecodeError(.typeMismatch(expected: allowOpaque ? "non-empty string" : "uuid string"), field: key)
                    }
                    return
                }
                let objectID = UUID16(parsing: element.subSlice(from: 1, length: element.length - 2))
                guard allowOpaque || objectID != nil else {
                    if failure == nil {
                        failure = WireDecodeError(.typeMismatch(expected: "uuid string"), field: key)
                    }
                    return
                }
                do throws(WireDecodeError) { try body(objectID) } catch {
                    if failure == nil { failure = error }
                }
            }
        } catch {
            if failure == nil { failure = error }
        }
        if let failure { throw failure }
        #else
        // A reader that reaches here without the CBOR marker can only be a
        // JSON reader, which does not exist without `_JSONCore`. The `isCBOR`
        // early return above is the only reachable path in a CBOR-only build.
        throw WireDecodeError(.typeMismatch(expected: "uuid array"), field: key)
        #endif
    }

    /// Reads an optional raw value, treating an explicit `null` as absent.
    public func readOptionalRaw(_ key: StaticString) -> ByteSlice? {
        guard index.failure == nil, let slot = index.find(bytes: bytes, key: key), slot.kind != .nullValue else { return nil }
        return slice(slot.value)
    }

    @inline(__always) private func slice(_ range: Range<Int>) -> ByteSlice? {
        guard range.lowerBound >= 0, range.lowerBound <= range.upperBound, range.upperBound <= length else { return nil }
        return ByteSlice(pointer: bytes.advanced(by: range.lowerBound), length: range.count)
    }
}

/// A name borrowed from a validated text array for one synchronous comparison.
@_spi(AxolotyProtocol) @_spi(AxolotyRuntimeAdapter)
public struct WireStringContent: ~Sendable {
    fileprivate let content: ByteSlice
    fileprivate let isCBOR: Bool

    /// Compares borrowed text against literal UTF-8 without normalization.
    ///
    /// - Parameter utf8: The unescaped bytes to match.
    /// - Returns: Whether the entire decoded text matches.
    public borrowing func equals(utf8: ByteSlice) -> Bool {
        #if canImport(_JSONCore)
        if !isCBOR, content.findByteIndex(0x5C) != nil {
            var text = WireKeyCursor(bytes: content.pointer, range: 0..<content.length, decodesEscapes: true)
            var literal = WireKeyCursor(bytes: utf8.pointer, range: 0..<utf8.length, decodesEscapes: false)
            return wireSemanticKeysEqual(&text, &literal)
        }
        #endif
        return content == utf8
    }
}
