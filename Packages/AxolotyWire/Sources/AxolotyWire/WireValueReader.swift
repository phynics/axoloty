// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if canImport(_JSONCore)
import _JSONCore

/// The lexical kind of one complete JSON value.
public enum WireValueKind: UInt8, Sendable, Equatable {
    /// A JSON object.
    case object
    /// A JSON array.
    case array
    /// A JSON string.
    case string
    /// A JSON number.
    case number
    /// JSON `true`.
    case trueValue
    /// JSON `false`.
    case falseValue
    /// JSON `null`.
    case null
    /// No value was available.
    case invalid
}

/// A synchronous, noncopyable view of one complete borrowed JSON value.
///
/// The view can only be borrowed by the visitor that receives it. It has no
/// owned storage and cannot be retained across the visitor boundary.
public struct WireValueView: ~Copyable, ~Sendable {
    @usableFromInline let bytes: UnsafeRawPointer
    /// The encoded value length.
    public let length: Int
    private let maximumPayloadBytes: Int

    @usableFromInline
    init(bytes: UnsafeRawPointer, length: Int, maximumPayloadBytes: Int = WireBufferConfig.maxPayloadSize) {
        self.maximumPayloadBytes = maximumPayloadBytes
        self.bytes = bytes
        self.length = length
    }

    /// Returns one encoded byte while the view is borrowed.
    public borrowing func byte(at index: Int) -> UInt8? {
        guard index >= 0, index < length else { return nil }
        let span = unsafe RawSpan(
            _unsafeBytes: UnsafeRawBufferPointer(start: bytes, count: length)
        )
        return span[index]
    }

    /// Runs a synchronous callback over the encoded value without returning a
    /// slice that could outlive this borrowed view.
    public borrowing func withBorrowedByteSlice(_ body: (ByteSlice) -> Void) {
        body(ByteSlice(bytes: bytes.assumingMemoryBound(to: UInt8.self), length: length))
    }

    /// Compares encoded key-content bytes with a static key using JSON escape semantics.
    public borrowing func semanticEquals(_ key: StaticString) -> Bool {
        var left = WireKeyCursor(bytes: bytes, range: 0..<length, decodesEscapes: true)
        var right = WireKeyCursor(key: key)
        return wireSemanticKeysEqual(&left, &right)
    }

    /// Compares two borrowed encoded key-content views using JSON escape semantics.
    public borrowing func semanticEquals(_ other: borrowing WireValueView) -> Bool {
        var left = WireKeyCursor(bytes: bytes, range: 0..<length, decodesEscapes: true)
        var right = WireKeyCursor(bytes: other.bytes, range: 0..<other.length, decodesEscapes: true)
        return wireSemanticKeysEqual(&left, &right)
    }

    /// Compares a borrowed encoded key-content view with a scoped byte slice.
    public borrowing func semanticEquals(_ other: ByteSlice) -> Bool {
        var left = WireKeyCursor(bytes: bytes, range: 0..<length, decodesEscapes: true)
        let right = other.withBytes { pointer, count in
            var cursor = WireKeyCursor(bytes: pointer, range: 0..<count, decodesEscapes: true)
            return wireSemanticKeysEqual(&left, &cursor)
        }
        return right
    }

    /// The lexical kind of this borrowed value.
    public var kind: WireValueKind {
        guard let byte = byte(at: 0) else { return .invalid }
        switch byte {
        case 0x7B: return .object
        case 0x5B: return .array
        case 0x22: return .string
        case 0x2D, 0x30...0x39: return .number
        case 0x74: return .trueValue
        case 0x66: return .falseValue
        case 0x6E: return .null
        default: return .invalid
        }
    }

    /// Visits direct elements without exposing a copyable byte slice.
    public borrowing func withBorrowedArrayElements(_ body: (borrowing WireValueView) -> Void) throws(WireDecodeError) {
        try WireValueReader(bytes: bytes, length: length, maximumPayloadBytes: maximumPayloadBytes).withBorrowedArrayElements(body)
    }

    /// Visits decoded Unicode scalars in an encoded string-content range.
    public borrowing func withDecodedScalars(
        in range: Range<Int>,
        _ body: (UInt32) -> Void
    ) throws(WireDecodeError) {
        guard range.lowerBound >= 0, range.upperBound <= length else {
            throw WireDecodeError(.unexpectedEndOfInput, byteOffset: length)
        }
        var cursor = WireKeyCursor(bytes: bytes, range: range, decodesEscapes: true)
        while let scalar = cursor.nextScalar() { body(scalar) }
        guard cursor.isValid else { throw WireDecodeError(.invalidEscape, byteOffset: range.lowerBound) }
    }

    /// Visits direct object fields while this value remains borrowed.
    public borrowing func withObjectFields(_ body: (borrowing WireObjectField) -> Void) throws(WireDecodeError) {
        let reader = WireReader(bytes: bytes.assumingMemoryBound(to: UInt8.self), length: length, maximumPayloadBytes: maximumPayloadBytes)
        try reader.withObjectFields(body)
    }

    /// Borrows a nested value view synchronously.
    public borrowing func withBorrowedSubView(
        from start: Int,
        length count: Int,
        _ body: (borrowing WireValueView) -> Void
    ) {
        guard start >= 0, count >= 0, start <= length, count <= length - start else {
            body(WireValueView(bytes: bytes, length: 0))
            return
        }
        body(WireValueView(bytes: bytes.advanced(by: start), length: count, maximumPayloadBytes: maximumPayloadBytes))
    }
}

/// A borrowed view over one complete JSON value.
///
/// This is a small tokenizer-backed seam for portable consumers. It exposes
/// child ranges without introducing a second JSON parser in those consumers.
public struct WireValueReader: ~Copyable, ~Sendable {
    private let bytes: UnsafeRawPointer
    /// The number of bytes in the value.
    public let length: Int
    private let configuredLimit: Int?
    private var maximumPayloadBytes: Int { configuredLimit ?? WireBufferConfig.maxPayloadSize }

    /// Creates a reader over one borrowed complete JSON value.
    ///
    /// - Parameter value: The complete borrowed JSON value to inspect.
    public init(_ value: ByteSlice) {
        self.init(bytes: value.pointer, length: value.length)
    }

    /// Creates a bounded JSON visitor for a borrowed value.
    ///
    /// - Parameters:
    ///   - value: The complete JSON value.
    ///   - maximumPayloadBytes: Frame bound inherited by nested visits.
    public init(_ value: ByteSlice, maximumPayloadBytes: Int) {
        self.configuredLimit = max(0, maximumPayloadBytes)
        self.bytes = value.pointer
        self.length = value.length
    }

    @usableFromInline
    init(bytes: UnsafeRawPointer, length: Int, maximumPayloadBytes: Int? = nil) {
        self.configuredLimit = maximumPayloadBytes
        self.bytes = bytes
        self.length = length
    }

    /// The lexical kind of this value.
    public var kind: WireValueKind {
        guard let byte = byte(at: 0) else { return .invalid }
        switch byte {
        case 0x7B: return .object
        case 0x5B: return .array
        case 0x22: return .string
        case 0x2D, 0x30...0x39: return .number
        case 0x74: return .trueValue
        case 0x66: return .falseValue
        case 0x6E: return .null
        default: return .invalid
        }
    }

    /// Borrows this complete value as a noncopyable scoped view.
    public borrowing func withBorrowedValue(_ body: (borrowing WireValueView) -> Void) {
        body(WireValueView(bytes: bytes, length: length, maximumPayloadBytes: maximumPayloadBytes))
    }

    /// Borrows each direct field of an object value.
    public borrowing func withObjectFields(_ body: (borrowing WireObjectField) -> Void) throws(WireDecodeError) {
        guard length <= maximumPayloadBytes else { throw WireDecodeError(.payloadExceedsLimit, byteOffset: length) }
        guard kind == .object else { throw WireDecodeError(.typeMismatch(expected: "object")) }
        let reader = WireReader(bytes: bytes.assumingMemoryBound(to: UInt8.self), length: length, maximumPayloadBytes: maximumPayloadBytes)
        try reader.withObjectFields(body)
    }

    /// Borrows each direct element of an array value.
    public borrowing func withArrayElements(_ body: (ByteSlice) -> Void) throws(WireDecodeError) {
        guard length <= maximumPayloadBytes else {
            throw WireDecodeError(.payloadExceedsLimit, byteOffset: length)
        }
        guard kind == .array else { throw WireDecodeError(.typeMismatch(expected: "array")) }
        var elements = WireArrayElements()
        let failure = withUnsafeMutablePointer(to: &elements) { destination in
            WireReader(bytes: bytes.assumingMemoryBound(to: UInt8.self), length: length,
                       maximumPayloadBytes: maximumPayloadBytes, elements: destination).index.failure
        }
        if let failure { throw failure }
        for position in 0..<elements.count {
            let range = elements.ranges[position]
            body(ByteSlice(pointer: bytes.advanced(by: range.lowerBound), length: range.count))
        }
    }

    /// Borrows each direct array element as a noncopyable scoped view.
    public borrowing func withBorrowedArrayElements(_ body: (borrowing WireValueView) -> Void) throws(WireDecodeError) {
        try withArrayElements { element in
            body(WireValueView(bytes: element.pointer, length: element.length, maximumPayloadBytes: maximumPayloadBytes))
        }
    }

    /// Visits decoded Unicode scalar values in a JSON string.
    public borrowing func withStringScalars(_ body: (UInt32) -> Void) throws(WireDecodeError) {
        if let configuredLimit, length > configuredLimit {
            throw WireDecodeError(.payloadExceedsLimit, byteOffset: length)
        }
        guard kind == .string, length >= 2, byte(at: length - 1) == 0x22 else {
            throw WireDecodeError(.typeMismatch(expected: "string"))
        }
        var cursor = WireKeyCursor(
            bytes: bytes,
            range: 1..<(length - 1),
            decodesEscapes: true
        )
        while let scalar = cursor.nextScalar() { body(scalar) }
        guard cursor.isValid else { throw WireDecodeError(.invalidEscape, byteOffset: 0) }
    }

    /// Returns a byte from the borrowed value.
    @inline(__always) private func byte(at index: Int) -> UInt8? {
        guard index >= 0, index < length else { return nil }
        let span = unsafe RawSpan(
            _unsafeBytes: UnsafeRawBufferPointer(start: bytes, count: length)
        )
        return span[index]
    }
}

// Collect before invoking a visitor so a malformed suffix or the 513th
// direct element never exposes a partially validated array.
struct WireArrayElements {
    var count = 0
    var ranges = InlineArray<512, Range<Int>>(repeating: 0..<0)

    mutating func append(_ range: Range<Int>) throws(WireDecodeError) {
        guard count < ranges.count else {
            throw WireDecodeError(.fieldIndexOverflow, byteOffset: range.lowerBound)
        }
        ranges[count] = range
        count += 1
    }
}
#endif
