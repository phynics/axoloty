// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// The semantic-tag allow-list a ``CBORReader`` accepts.
///
/// Deterministic CBOR forbids tags outside a profile's allow-list because an
/// unknown tag changes how the tagged value must be interpreted. The
/// `axoloty/1` profile allows only the UUID tag (37) and the epoch-time tag (1).
public enum CBORTagPolicy: Sendable, Equatable {
    /// The `axoloty/1` allow-list: UUID (37) and epoch time (1).
    case profile
    /// Rejects every semantic tag.
    case none

    /// Returns whether the policy accepts the given tag number.
    ///
    /// - Parameter tag: The CBOR tag number.
    public func allows(_ tag: UInt64) -> Bool {
        switch self {
        case .none:
            return false
        case .profile:
            return tag == 37 || tag == 1
        }
    }
}

/// A bounded, allocation-free, deterministic CBOR (RFC 8949) reader.
///
/// The reader walks a caller-owned byte buffer without copying or allocating.
/// It enforces the `axoloty/1` core deterministic rules:
///
/// * definite lengths only; indefinite-length items are rejected
/// * shortest-form arguments; non-minimal integers and lengths are rejected
/// * semantic tags restricted to the configured ``CBORTagPolicy``
/// * containers bounded by ``WireBufferConfig/maxCBORNestingDepth``
/// * duplicate map keys rejected for text, byte-string, and integer keys
///
/// The reader borrows its backing bytes. Keep it and every ``ByteSlice`` it
/// returns inside the caller's synchronous buffer scope: do not cross `await`,
/// create a `Task`, hop to an actor, or capture the reader in an escaping
/// closure. Copy data before any such hop.
public struct CBORReader: ~Sendable {
    /// The raw pointer to the CBOR byte buffer.
    @usableFromInline let bytes: UnsafePointer<UInt8>
    /// The number of valid bytes pointed to by ``bytes``.
    public let byteCount: Int
    /// The current read offset into the buffer.
    public private(set) var offset: Int
    /// The maximum container nesting this reader accepts.
    public let maximumDepth: Int
    /// The semantic-tag allow-list.
    public let tagPolicy: CBORTagPolicy
    /// The maximum byte-string or text-string length this reader accepts.
    public let maximumStringLength: Int

    /// Creates a reader over a caller-owned CBOR byte buffer.
    ///
    /// - Parameters:
    ///   - bytes: A pointer to the CBOR bytes.
    ///   - length: The number of valid bytes at `bytes`.
    ///   - maximumDepth: Maximum container nesting. Defaults to
    ///     ``WireBufferConfig/maxCBORNestingDepth``.
    ///   - tagPolicy: The semantic-tag allow-list. Defaults to the
    ///     `axoloty/1` profile allow-list.
    ///   - maximumStringLength: Maximum string length in bytes. Defaults to
    ///     ``WireBufferConfig/maxPayloadSize``.
    public init(
        bytes: UnsafePointer<UInt8>,
        length: Int,
        maximumDepth: Int = WireBufferConfig.maxCBORNestingDepth,
        tagPolicy: CBORTagPolicy = .profile,
        maximumStringLength: Int = WireBufferConfig.maxPayloadSize
    ) {
        self.bytes = bytes
        self.byteCount = max(0, length)
        self.offset = 0
        self.maximumDepth = max(0, maximumDepth)
        self.tagPolicy = tagPolicy
        self.maximumStringLength = max(0, maximumStringLength)
    }

    /// Whether the reader has consumed every input byte.
    public var isAtEnd: Bool { offset >= byteCount }

    /// The number of unread bytes.
    public var remaining: Int { max(0, byteCount - offset) }

    /// The major type of the next item without consuming it, or `nil` at the end.
    var peekMajorType: UInt8? { offset < byteCount ? bytes[offset] >> 5 : nil }
}

extension CBORReader {
    // MARK: - Head parsing

    @inline(__always)
    private mutating func readInitial() throws(WireDecodeError) -> (major: UInt8, additional: UInt8, start: Int) {
        let start = offset
        guard offset < byteCount else {
            throw WireDecodeError(.unexpectedEndOfInput, byteOffset: start)
        }
        let initial = bytes[offset]
        offset += 1
        return (initial >> 5, initial & 0x1F, start)
    }

    @inline(__always)
    private mutating func readBigEndian(_ count: Int) throws(WireDecodeError) -> UInt64 {
        guard count >= 0, count <= remaining else {
            throw WireDecodeError(.unexpectedEndOfInput, byteOffset: offset)
        }
        var value: UInt64 = 0
        for index in 0..<count {
            value = (value << 8) | UInt64(bytes[offset + index])
        }
        offset += count
        return value
    }

    private mutating func readArgument(
        major: UInt8, additional: UInt8, start: Int
    ) throws(WireDecodeError) -> UInt64 {
        switch additional {
        case 0...23:
            return UInt64(additional)
        case 24:
            let value = try readBigEndian(1)
            guard value >= 24 else {
                throw WireDecodeError(.cborNonMinimalInteger, byteOffset: start)
            }
            return value
        case 25:
            let value = try readBigEndian(2)
            guard value > 0xFF else {
                throw WireDecodeError(.cborNonMinimalInteger, byteOffset: start)
            }
            return value
        case 26:
            let value = try readBigEndian(4)
            guard value > 0xFFFF else {
                throw WireDecodeError(.cborNonMinimalInteger, byteOffset: start)
            }
            return value
        case 27:
            let value = try readBigEndian(8)
            guard value > 0xFFFF_FFFF else {
                throw WireDecodeError(.cborNonMinimalInteger, byteOffset: start)
            }
            return value
        case 31:
            throw WireDecodeError(.cborIndefiniteLength, byteOffset: start)
        default:
            throw WireDecodeError(.cborInvalidAdditionalInfo, byteOffset: start)
        }
    }

    private mutating func readHead(major expected: UInt8) throws(WireDecodeError) -> UInt64 {
        let (major, additional, start) = try readInitial()
        guard major == expected else {
            throw WireDecodeError(.cborUnexpectedMajorType(expected: expected), byteOffset: start)
        }
        return try readArgument(major: major, additional: additional, start: start)
    }

    // MARK: - Integers

    /// Reads an unsigned integer (CBOR major type 0).
    ///
    /// - Throws: ``WireDecodeError`` when the item is not a minimally encoded
    ///   unsigned integer.
    public mutating func readUnsigned() throws(WireDecodeError) -> UInt64 {
        try readHead(major: 0)
    }

    /// Reads a negative integer (CBOR major type 1) as `-1 - n`.
    ///
    /// - Throws: ``WireDecodeError`` when the item is not a minimally encoded
    ///   negative integer or the result overflows `Int64`.
    public mutating func readNegative() throws(WireDecodeError) -> Int64 {
        let start = offset
        let value = try readHead(major: 1)
        guard value <= UInt64(Int64.max) else {
            throw WireDecodeError(.integerOverflow, byteOffset: start)
        }
        return -1 - Int64(value)
    }

    /// Reads an integer of either sign (CBOR major type 0 or 1).
    ///
    /// - Throws: ``WireDecodeError`` when the item is not an integer or the
    ///   value overflows `Int64`.
    public mutating func readInteger() throws(WireDecodeError) -> Int64 {
        let start = offset
        let (major, additional, _) = try readInitial()
        switch major {
        case 0:
            let value = try readArgument(major: major, additional: additional, start: start)
            guard value <= UInt64(Int64.max) else {
                throw WireDecodeError(.integerOverflow, byteOffset: start)
            }
            return Int64(value)
        case 1:
            let value = try readArgument(major: major, additional: additional, start: start)
            guard value <= UInt64(Int64.max) else {
                throw WireDecodeError(.integerOverflow, byteOffset: start)
            }
            return -1 - Int64(value)
        default:
            throw WireDecodeError(.cborUnexpectedMajorType(expected: 0), byteOffset: start)
        }
    }

    // MARK: - Strings

    /// Reads a definite-length byte string (CBOR major type 2).
    ///
    /// - Throws: ``WireDecodeError`` when the item is not a byte string, the
    ///   declared length exceeds ``maximumStringLength``, or the input ends
    ///   early.
    public mutating func readByteString() throws(WireDecodeError) -> ByteSlice {
        try readString(major: 2)
    }

    /// Reads a definite-length text string (CBOR major type 3).
    ///
    /// The returned bytes are validated as UTF-8.
    ///
    /// - Throws: ``WireDecodeError`` when the item is not a text string, the
    ///   declared length exceeds ``maximumStringLength``, the bytes are not
    ///   valid UTF-8, or the input ends early.
    public mutating func readTextString() throws(WireDecodeError) -> ByteSlice {
        let slice = try readString(major: 3)
        guard Self.isValidUTF8(slice) else {
            throw WireDecodeError(.invalidUTF8, byteOffset: offset - slice.length)
        }
        return slice
    }

    private mutating func readString(major: UInt8) throws(WireDecodeError) -> ByteSlice {
        let start = offset
        let length = try readHead(major: major)
        guard length <= UInt64(maximumStringLength) else {
            throw WireDecodeError(.payloadExceedsLimit, byteOffset: start)
        }
        let count = Int(length)
        guard count <= remaining else {
            throw WireDecodeError(.unexpectedEndOfInput, byteOffset: offset)
        }
        let slice = ByteSlice(pointer: bytes.advanced(by: offset), length: count)
        offset += count
        return slice
    }

    // MARK: - Simple values

    /// Reads a boolean (CBOR simple values 20 and 21).
    ///
    /// - Throws: ``WireDecodeError`` when the item is not a boolean.
    public mutating func readBool() throws(WireDecodeError) -> Bool {
        let (major, additional, start) = try readInitial()
        guard major == 7 else {
            throw WireDecodeError(.cborUnexpectedMajorType(expected: 7), byteOffset: start)
        }
        switch additional {
        case 20: return false
        case 21: return true
        default:
            throw WireDecodeError(.cborUnexpectedMajorType(expected: 7), byteOffset: start)
        }
    }

    /// Reads and validates a CBOR null (simple value 22).
    ///
    /// - Throws: ``WireDecodeError`` when the item is not null.
    public mutating func readNull() throws(WireDecodeError) {
        let (major, additional, start) = try readInitial()
        guard major == 7, additional == 22 else {
            throw WireDecodeError(.cborUnexpectedMajorType(expected: 7), byteOffset: start)
        }
    }

    // MARK: - Containers

    /// Reads an array header (CBOR major type 4) and returns its item count.
    ///
    /// - Throws: ``WireDecodeError`` when the item is not an array or the
    ///   count overflows `Int`.
    public mutating func readArrayHeader() throws(WireDecodeError) -> Int {
        try readCount(major: 4)
    }

    /// Reads a map header (CBOR major type 5) and returns its pair count.
    ///
    /// - Throws: ``WireDecodeError`` when the item is not a map or the count
    ///   overflows `Int`.
    public mutating func readMapHeader() throws(WireDecodeError) -> Int {
        try readCount(major: 5)
    }

    private mutating func readCount(major: UInt8) throws(WireDecodeError) -> Int {
        let start = offset
        let value = try readHead(major: major)
        guard value <= UInt64(Int.max) else {
            throw WireDecodeError(.integerOverflow, byteOffset: start)
        }
        return Int(value)
    }

    // MARK: - Tags

    /// Reads a semantic tag (CBOR major type 6) and validates it against the
    /// tag policy.
    ///
    /// - Throws: ``WireDecodeError`` when the item is not a tag or the tag is
    ///   outside the allow-list.
    public mutating func readTag() throws(WireDecodeError) -> UInt64 {
        let start = offset
        let tag = try readHead(major: 6)
        guard tagPolicy.allows(tag) else {
            throw WireDecodeError(.cborUnsupportedTag, byteOffset: start)
        }
        return tag
    }

    /// Reads a UUID as tag 37 followed by a 16-byte byte string, or as the
    /// canonical 36-byte hyphenated text string.
    ///
    /// The tag-37 byte-string form is the canonical `axoloty/1` form. Readers
    /// accept the text form as well so a non-conforming peer stays decodable.
    /// The tag is validated against ``tagPolicy``, so a `.none` policy rejects
    /// tag 37 exactly as it does on the skip path.
    ///
    /// - Throws: ``WireDecodeError`` when the item is neither a tag-37 UUID nor
    ///   a canonical text UUID, the tag is not allowed, or the byte string is
    ///   not 16 bytes long.
    public mutating func readUUID() throws(WireDecodeError) -> UUID16 {
        let start = offset
        guard offset < byteCount else {
            throw WireDecodeError(.unexpectedEndOfInput, byteOffset: start)
        }
        let major = bytes[offset] >> 5
        switch major {
        case 6:
            let tag = try readTag()
            guard tag == 37 else {
                throw WireDecodeError(.cborUnsupportedTag, byteOffset: start)
            }
            let slice = try readByteString()
            guard slice.length == 16 else {
                throw WireDecodeError(.malformedUUID, byteOffset: start)
            }
            var raw: (UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8,
                      UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8, UInt8) =
                (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)
            withUnsafeMutableBytes(of: &raw) { destination in
                slice.withBytes { source, length in
                    for index in 0..<length {
                        destination[index] = source.load(fromByteOffset: index, as: UInt8.self)
                    }
                }
            }
            return UUID16(bytes: raw)
        case 3:
            let slice = try readTextString()
            guard let uuid = UUID16(parsing: slice) else {
                throw WireDecodeError(.malformedUUID, byteOffset: start)
            }
            return uuid
        default:
            throw WireDecodeError(.cborUnexpectedMajorType(expected: 6), byteOffset: start)
        }
    }

    // MARK: - Floating point

    /// Reads a CBOR floating-point value of any width.
    ///
    /// Half-precision, single-precision, and double-precision encodings are
    /// all accepted and widened to `Double`.
    ///
    /// - Throws: ``WireDecodeError`` when the item is not a floating-point
    ///   value.
    public mutating func readFloat() throws(WireDecodeError) -> Double {
        let (major, additional, start) = try readInitial()
        guard major == 7 else {
            throw WireDecodeError(.cborUnexpectedMajorType(expected: 7), byteOffset: start)
        }
        switch additional {
        case 25:
            let bits = try readBigEndian(2)
            return Self.halfToDouble(UInt16(truncatingIfNeeded: bits))
        case 26:
            let bits = try readBigEndian(4)
            return Self.singleToDouble(UInt32(truncatingIfNeeded: bits))
        case 27:
            let bits = try readBigEndian(8)
            return Double(bitPattern: bits)
        default:
            throw WireDecodeError(.cborUnexpectedMajorType(expected: 7), byteOffset: start)
        }
    }

    // MARK: - Skipping

    /// Skips one complete CBOR item, validating its structure.
    ///
    /// Counts arrays, maps and tags from the root. Scalars cost no levels.
    /// A standalone root map retains the field limit. Nested maps are
    /// checked for duplicate keys without a separate key count limit. The
    /// check has a fixed work limit for unsorted keys that start 2,048 bytes
    /// or more into the item. Sorted maps do not reach it.
    ///
    /// - Throws: ``WireDecodeError`` when the item is malformed, exceeds the
    ///   nesting bound, or exceeds the work limit for unsorted keys.
    public mutating func skipItem() throws(WireDecodeError) {
        var rescanWork = 0
        try skipItem(depth: 0, rescanWork: &rescanWork)
    }

    /// Skips one item with the rules of ``skipItem()``, except that a root map
    /// can hold any number of keys. Use it for a value that a frame nests.
    mutating func skipNestedItem() throws(WireDecodeError) {
        var keys = MapKeyStarts(base: offset)
        try walkItem(depth: 0, limitsRootKeys: false, keys: &keys)
    }

    /// Skips one item that a reader has already validated. It checks no keys
    /// again, so its cost is linear.
    mutating func skipValidatedItem() throws(WireDecodeError) {
        var pending: UInt = 1
        while pending > 0 {
            let (major, additional, start) = try readInitial()
            pending -= 1
            let children = try skipHead(major: major, additional: additional, start: start, validateText: false)
            guard children <= UInt.max - pending else {
                throw WireDecodeError(.integerOverflow, byteOffset: start)
            }
            pending += children
        }
    }

    struct Container {
        var remaining: UInt = 0
        // Offset of the first pair. Zero is reserved for arrays and tags,
        // since even an empty map has a one-byte head.
        var mapStart = 0
        // Minimal integer and string encodings are prefix-free. Keep the
        // greatest comparable key so a deterministic map stays linear even
        // after the fixed bitmap runs out. Zero cannot be a key offset.
        var greatestKey = 0

        var expectsKey: Bool { mapStart != 0 && remaining.isMultiple(of: 2) }
    }

    private mutating func skipItem(depth: Int, rescanWork: inout Int) throws(WireDecodeError) {
        var keys = MapKeyStarts(base: offset, rescanWork: rescanWork)
        defer { rescanWork = keys.rescanWork }
        try walkItem(depth: depth, limitsRootKeys: depth == 0, keys: &keys)
    }

    private mutating func walkItem(
        depth: Int, limitsRootKeys: Bool, keys: inout MapKeyStarts
    ) throws(WireDecodeError) {
        var stack = WireNestingStorage(repeating: Container())
        var open = 0
        var rootKeyCount = 0
        repeat {
            let (major, additional, start) = try readInitial()
            if major >= 4 && major <= 6 && depth + open >= maximumDepth {
                throw WireDecodeError(.cborNestingTooDeep, byteOffset: start)
            }
            let children = try skipHead(major: major, additional: additional, start: start)
            if open > 0 {
                if stack[open - 1].expectsKey && major <= 3 {
                    let first = stack[open - 1].mapStart
                    try checkKey(start: start, first: first, greatest: &stack[open - 1].greatestKey, keys: &keys)
                    if limitsRootKeys && open == 1 {
                        guard rootKeyCount < WireBufferConfig.maxIndexedFields else {
                            throw WireDecodeError(.fieldIndexOverflow, byteOffset: start)
                        }
                        rootKeyCount += 1
                    }
                }
                stack[open - 1].remaining -= 1
            }
            if children > 0 {
                if open == stack.count {
                    // Only a standalone reader with an explicitly larger
                    // maximumDepth can exceed the profile's inline stack.
                    offset = start
                    try walkItem(depth: depth + open, limitsRootKeys: false, keys: &keys)
                } else {
                    stack[open] = Container(remaining: children, mapStart: major == 5 ? offset : 0)
                    open += 1
                }
            }
            while open > 0 && stack[open - 1].remaining == 0 {
                open -= 1
                if stack[open].mapStart != 0 {
                    keys.clear(from: stack[open].mapStart, to: offset)
                }
            }
        } while open > 0
    }

    // Consume a scalar or a container head and report how many immediate
    // children follow. A map has two children per pair, which fits in UInt
    // for every representable Int pair count.
    private mutating func skipHead(
        major: UInt8, additional: UInt8, start: Int, validateText: Bool = true
    ) throws(WireDecodeError) -> UInt {
        switch major {
        case 0, 1:
            _ = try readArgument(major: major, additional: additional, start: start)
        case 2, 3:
            let length = try readArgument(major: major, additional: additional, start: start)
            guard length <= UInt64(maximumStringLength) else {
                throw WireDecodeError(.payloadExceedsLimit, byteOffset: start)
            }
            guard length <= UInt64(remaining) else {
                throw WireDecodeError(.unexpectedEndOfInput, byteOffset: start)
            }
            let count = Int(length)
            if major == 3 && validateText {
                let slice = ByteSlice(pointer: bytes.advanced(by: offset), length: count)
                guard Self.isValidUTF8(slice) else {
                    throw WireDecodeError(.invalidUTF8, byteOffset: offset)
                }
            }
            offset += count
        case 4, 5:
            let count = try readArgument(major: major, additional: additional, start: start)
            guard count <= UInt64(Int.max) else {
                throw WireDecodeError(.integerOverflow, byteOffset: start)
            }
            return major == 5 ? UInt(count) * 2 : UInt(count)
        case 6:
            let tag = try readArgument(major: major, additional: additional, start: start)
            guard tagPolicy.allows(tag) else {
                throw WireDecodeError(.cborUnsupportedTag, byteOffset: start)
            }
            if tag == 37 {
                // A UUID tag must wrap a 16-byte byte string. Skipping without
                // the shape check would accept `37(h'00')` or `37(42)`, which
                // `readUUID` rejects.
                let itemStart = offset
                let (itemMajor, itemAdditional, _) = try readInitial()
                guard itemMajor == 2 else {
                    throw WireDecodeError(.malformedUUID, byteOffset: itemStart)
                }
                let length = try readArgument(major: itemMajor, additional: itemAdditional, start: itemStart)
                guard length == 16 else {
                    throw WireDecodeError(.malformedUUID, byteOffset: itemStart)
                }
                guard length <= UInt64(remaining) else {
                    throw WireDecodeError(.unexpectedEndOfInput, byteOffset: itemStart)
                }
                offset += Int(length)
            } else {
                return 1
            }
        case 7:
            try skipSimpleOrFloat(additional: additional, start: start)
        default:
            throw WireDecodeError(.cborUnexpectedMajorType(expected: 0), byteOffset: start)
        }
        return 0
    }

    private mutating func skipSimpleOrFloat(additional: UInt8, start: Int) throws(WireDecodeError) {
        switch additional {
        case 0...19, 23:
            // 0-19 are unassigned and 23 is `undefined`; the profile carries
            // only false, true, and null.
            throw WireDecodeError(.cborUnsupportedSimpleValue, byteOffset: start)
        case 20, 21, 22:
            // false, true, and null use the direct form.
            break
        case 24:
            let value = try readBigEndian(1)
            // Preferred serialization requires simple values 0-23 to use the
            // direct form rather than the one-byte extension.
            guard value >= 24 else {
                throw WireDecodeError(.cborNonMinimalInteger, byteOffset: start)
            }
            // Every extended-form simple value (24-255) is reserved or
            // unassigned, so the profile rejects it.
            throw WireDecodeError(.cborUnsupportedSimpleValue, byteOffset: start)
        case 25:
            _ = try readBigEndian(2)
        case 26:
            _ = try readBigEndian(4)
        case 27:
            _ = try readBigEndian(8)
        case 31:
            throw WireDecodeError(.cborIndefiniteLength, byteOffset: start)
        default:
            throw WireDecodeError(.cborInvalidAdditionalInfo, byteOffset: start)
        }
    }

    // MARK: - Map duplicate detection

    // One bit per input byte in the first 2,048 bytes. At a key boundary all
    // child maps have closed, so the marks since this map began belong
    // exactly to its earlier keys within that window.
    struct MapKeyStarts {
        // An unordered map beyond the bitmap compares each key with every
        // earlier key. The limit stops such a map before its cost becomes
        // quadratic in the frame size. Sorted keys never use it.
        static let rescanLimit = 1 << 24
        // Reading one item costs about as much as comparing eight bytes.
        static let rescanItemCost = 8

        let base: Int
        var words = InlineArray<64, UInt32>(repeating: 0)
        var rescanWork: Int

        init(base: Int, rescanWork: Int = 0) {
            self.base = base
            self.rescanWork = rescanWork
        }

        var capacity: Int { words.count * 32 }

        mutating func clear(from first: Int, to end: Int) {
            let lower = first - base
            let upper = min(end - base, capacity)
            guard lower < upper else { return }
            // Bytes after end have not yet been visited.
            words[lower / 32] &= (UInt32(1) << (lower % 32)) - 1
            for index in (lower / 32 + 1)..<((upper + 31) / 32) { words[index] = 0 }
        }

        mutating func insert(
            _ key: Range<Int>, since first: Int, bytes: UnsafePointer<UInt8>
        ) throws(WireDecodeError) {
            let lower = first - base
            let upper = key.lowerBound - base
            for index in (lower / 32)...(upper / 32) {
                var bits = words[index]
                if index == lower / 32 { bits &= UInt32.max << (lower % 32) }
                while bits != 0 {
                    let previous = base + index * 32 + bits.trailingZeroBitCount
                    try CBORReader.rejectDuplicate(bytes, previous: previous, key: key)
                    bits &= bits - 1
                }
            }
            words[upper / 32] |= UInt32(1) << (upper % 32)
        }
    }

    // Minimal integer and string encodings are prefix-free. Equality of
    // their encoded bytes includes the major type and length. Returns the
    // number of equal bytes before the first difference.
    @discardableResult
    private static func rejectDuplicate(
        _ bytes: UnsafePointer<UInt8>, previous: Int, key: Range<Int>
    ) throws(WireDecodeError) -> Int {
        for index in 0..<key.count where bytes[previous + index] != bytes[key.lowerBound + index] {
            return index
        }
        throw WireDecodeError(.cborDuplicateMapKey, byteOffset: key.lowerBound)
    }

    private func checkKey(
        start: Int, first: Int, greatest: inout Int, keys: inout MapKeyStarts
    ) throws(WireDecodeError) {
        let extendsOrder = greatest == 0 || keyPrecedes(greatest, start..<offset)
        if extendsOrder { greatest = start }
        if start - keys.base < keys.capacity {
            try keys.insert(start..<offset, since: first, bytes: bytes)
            return
        }
        guard !extendsOrder else { return }
        // Readers also accept unordered maps. Beyond the bitmap compare the
        // key with earlier keys, skipping validated strings by length. Do
        // not rescan UTF-8 or launch nested duplicate checks on the prefix.
        var cursor = self
        cursor.offset = first
        while cursor.offset < start {
            keys.rescanWork += try Self.rejectDuplicate(bytes, previous: cursor.offset, key: start..<offset)
            var pending: UInt = 2
            while pending > 0 {
                keys.rescanWork += MapKeyStarts.rescanItemCost
                guard keys.rescanWork <= MapKeyStarts.rescanLimit else {
                    throw WireDecodeError(.payloadExceedsLimit, byteOffset: start)
                }
                let head = try cursor.readInitial()
                pending -= 1
                let children = try cursor.skipHead(
                    major: head.major, additional: head.additional, start: head.start, validateText: false
                )
                guard children <= UInt.max - pending else {
                    throw WireDecodeError(.integerOverflow, byteOffset: head.start)
                }
                pending += children
            }
        }
    }

    private func keyPrecedes(_ previous: Int, _ key: Range<Int>) -> Bool {
        for index in 0..<key.count {
            let left = bytes[previous + index]
            let right = bytes[key.lowerBound + index]
            if left != right { return left < right }
        }
        return false
    }

    // MARK: - Helpers

    private static func isValidUTF8(_ slice: ByteSlice) -> Bool {
        slice.withBytes { pointer, length in
            let bytes = pointer.assumingMemoryBound(to: UInt8.self)
            var index = 0
            while index < length {
                let first = bytes[index]
                if first < 0x80 {
                    if length - index >= 8,
                       pointer.loadUnaligned(fromByteOffset: index, as: UInt64.self) & 0x8080_8080_8080_8080 == 0 {
                        index += 8
                        continue
                    }
                    index += 1
                    continue
                }
                let continuationCount: Int
                var scalar: UInt32
                if first & 0xE0 == 0xC0 {
                    continuationCount = 1
                    scalar = UInt32(first & 0x1F)
                } else if first & 0xF0 == 0xE0 {
                    continuationCount = 2
                    scalar = UInt32(first & 0x0F)
                } else if first & 0xF8 == 0xF0 {
                    continuationCount = 3
                    scalar = UInt32(first & 0x07)
                } else {
                    return false
                }
                guard continuationCount < length - index else { return false }
                for offset in 1...continuationCount {
                    let next = bytes[index + offset]
                    guard next & 0xC0 == 0x80 else { return false }
                    scalar = (scalar << 6) | UInt32(next & 0x3F)
                }
                switch continuationCount {
                case 1 where scalar < 0x80: return false
                case 2 where scalar < 0x800: return false
                case 3 where scalar < 0x10000: return false
                default: break
                }
                if scalar > 0x10FFFF { return false }
                if scalar >= 0xD800 && scalar <= 0xDFFF { return false }
                index += continuationCount + 1
            }
            return true
        }
    }

    private static func halfToDouble(_ half: UInt16) -> Double {
        let sign = UInt64(half & 0x8000) << 48
        let exponent = UInt64((half >> 10) & 0x1F)
        let mantissa = UInt64(half & 0x3FF)
        if exponent == 0 {
            if mantissa == 0 {
                return Double(bitPattern: sign)
            }
            var shift = -1
            var significand = mantissa
            repeat {
                shift += 1
                significand <<= 1
            } while significand & 0x400 == 0
            let fraction = (significand & 0x3FF) << 42
            let biasedExponent = UInt64(1023 - 15 - shift) << 52
            return Double(bitPattern: sign | biasedExponent | fraction)
        }
        if exponent == 0x1F {
            if mantissa == 0 {
                return Double(bitPattern: sign | 0x7FF0_0000_0000_0000)
            }
            return Double.nan
        }
        let fraction = mantissa << 42
        let biasedExponent = (exponent + 1023 - 15) << 52
        return Double(bitPattern: sign | biasedExponent | fraction)
    }

    /// Widens a single-precision bit pattern to `Double` without a compiler-rt
    /// float conversion.
    ///
    /// The Embedded Swift partial link rejects unresolved `__extendsfdf2`, so
    /// the widening is done with bit manipulation. The value is exact: every
    /// `Float` maps to a `Double` with the same sign, a widened exponent, and a
    /// fraction shifted left by 29 bits.
    ///
    /// - Parameter bits: The single-precision bit pattern.
    /// - Returns: The equivalent double-precision value.
    private static func singleToDouble(_ bits: UInt32) -> Double {
        let sign = UInt64(bits & 0x8000_0000) << 32
        let exponent = UInt64((bits >> 23) & 0xFF)
        let fraction = UInt64(bits & 0x007F_FFFF)
        if exponent == 0xFF {
            return Double(bitPattern: sign | 0x7FF0_0000_0000_0000 | (fraction << 29))
        }
        if exponent == 0 {
            if fraction == 0 { return Double(bitPattern: sign) }
            // Subnormal: normalize the leading one into the double exponent.
            var shift = 0
            var significand = fraction
            repeat {
                shift += 1
                significand <<= 1
            } while significand & 0x0080_0000 == 0
            let mantissa = (significand & 0x007F_FFFF) << 29
            let biasedExponent = UInt64(897 - shift) << 52
            return Double(bitPattern: sign | biasedExponent | mantissa)
        }
        let biasedExponent = (exponent + 1023 - 127) << 52
        return Double(bitPattern: sign | biasedExponent | (fraction << 29))
    }
}

// MARK: - Borrowed field-index support

extension CBORReader {
    /// Reads one map key as a text string and returns its content range.
    ///
    /// The `axoloty/1` profile carries only text keys, so a map key that is
    /// not a text string is a decode failure rather than an unmatched entry.
    /// The key's bytes are validated as UTF-8 with the same rules as
    /// ``readTextString()``.
    ///
    /// - Returns: The key's content range, excluding the head.
    /// - Throws: ``WireDecodeError`` when the key is not a text string, is
    ///   not minimally encoded, is not valid UTF-8, or the input ends early.
    @usableFromInline
    mutating func readTextKeyRange() throws(WireDecodeError) -> Range<Int> {
        let start = offset
        let (major, additional, _) = try readInitial()
        guard major == 3 else {
            throw WireDecodeError(.cborUnexpectedMajorType(expected: 3), byteOffset: start)
        }
        let contentStart = try validatedContentStart(major: major, additional: additional, start: start)
        let content = ByteSlice(pointer: bytes.advanced(by: contentStart), length: offset - contentStart)
        guard Self.isValidUTF8(content) else {
            throw WireDecodeError(.invalidUTF8, byteOffset: contentStart)
        }
        return contentStart..<offset
    }

    /// Reads one complete item and reports its lexical kind and byte ranges.
    ///
    /// The item is validated with the same deterministic rules as
    /// ``skipItem()``. The value range covers the complete encoded item
    /// including its head; the content range excludes the head for byte and
    /// text strings.
    ///
    /// - Parameter rescanWork: The work already spent on unsorted keys. All
    ///   items of one map share the limit, so more fields never allow more work.
    /// - Returns: The item's ``WireTokenKind``, its complete value range, and
    ///   its content range.
    /// - Throws: ``WireDecodeError`` when the item is malformed, is not
    ///   minimally encoded, exceeds a bound, or the input ends early.
    @usableFromInline
    mutating func readIndexedItem(
        rescanWork: inout Int
    ) throws(WireDecodeError) -> (kind: WireTokenKind, value: Range<Int>, content: Range<Int>) {
        let start = offset
        let (major, additional, argumentStart) = try readInitial()
        switch major {
        case 0, 1:
            _ = try readArgument(major: major, additional: additional, start: argumentStart)
            return (.number, start..<offset, start..<offset)
        case 2, 3:
            let contentStart = try validatedContentStart(major: major, additional: additional, start: start)
            if major == 3 {
                let content = ByteSlice(pointer: bytes.advanced(by: contentStart), length: offset - contentStart)
                guard Self.isValidUTF8(content) else {
                    throw WireDecodeError(.invalidUTF8, byteOffset: contentStart)
                }
            }
            let kind: WireTokenKind = major == 3 ? .string : .byteString
            return (kind, start..<offset, contentStart..<offset)
        case 4, 5, 6:
            // The indexed envelope map is already open.
            offset = start
            try skipItem(depth: 1, rescanWork: &rescanWork)
            let kind: WireTokenKind = major == 4 ? .array : (major == 5 ? .object : .tag)
            return (kind, start..<offset, start..<offset)
        case 7:
            try skipSimpleOrFloat(additional: additional, start: argumentStart)
            let kind: WireTokenKind
            switch additional {
            case 20: kind = .falseValue
            case 21: kind = .trueValue
            case 22: kind = .nullValue
            default: kind = .number
            }
            return (kind, start..<offset, start..<offset)
        default:
            throw WireDecodeError(.cborUnexpectedMajorType(expected: 0), byteOffset: start)
        }
    }

    /// Parses a string head, validates its bounds, and advances past the
    /// content. Returns the content start offset.
    private mutating func validatedContentStart(
        major: UInt8, additional: UInt8, start: Int
    ) throws(WireDecodeError) -> Int {
        let length = try readArgument(major: major, additional: additional, start: start)
        guard length <= UInt64(maximumStringLength), length <= UInt64(Int.max) else {
            throw WireDecodeError(.payloadExceedsLimit, byteOffset: start)
        }
        let count = Int(length)
        guard count <= remaining else {
            throw WireDecodeError(.unexpectedEndOfInput, byteOffset: offset)
        }
        let contentStart = offset
        offset = contentStart + count
        return contentStart
    }
}
