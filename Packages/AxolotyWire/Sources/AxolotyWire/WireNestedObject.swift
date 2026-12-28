// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// An object that a frame nests, read without an index of its fields.
///
/// The root of a frame has at most ``WireBufferConfig/maxIndexedFields`` keys.
/// A nested object has no such limit, so each read walks its fields. The
/// object borrows the frame. Use it only while the frame stays pinned.
@_spi(AxolotyProtocol)
public struct WireNestedObject: ~Sendable {
    // One complete object that a reader has already validated.
    private let bytes: UnsafePointer<UInt8>
    private let length: Int
    private let isCBOR: Bool

    fileprivate init(_ value: ByteSlice, isCBOR: Bool) {
        self.bytes = value.pointer.assumingMemoryBound(to: UInt8.self)
        self.length = value.length
        self.isCBOR = isCBOR
    }

    /// Whether no key repeats and, in CBOR, each key is a text string.
    ///
    /// The other reads return the first match, so call this before them
    /// unless the object is known to pass. The time is bounded: an object that
    /// exceeds the work limit of the check returns `false`.
    ///
    /// `@inline(never)` keeps the key table out of the stack slot of the caller.
    @inline(never)
    public func hasValidKeys() -> Bool {
        if isCBOR {
            // The frame reader refused repeated keys at every level, but it
            // accepts nested keys that are not text.
            return (try? forEachCBORField { _, _ in true }) != nil
        }
        var check = WireJSONKeyCheck(bytes: UnsafeBufferPointer(start: bytes, count: length))
        do throws(WireDecodeError) {
            try check.checkAll()
            return true
        } catch {
            return false
        }
    }

    /// Returns string content, encoded as ``WireReader/readString(_:)`` returns it.
    ///
    /// - Parameter key: The field to read.
    /// - Returns: The content, or `nil` when the field is absent or not a string.
    public func readString(_ key: StaticString) -> ByteSlice? {
        if isCBOR {
            guard var value = cborValue(key) else { return nil }
            return try? value.readTextString()
        }
        var fields = WireJSONFieldCursor(bytes: UnsafeBufferPointer(start: bytes, count: length))
        while let field = fields.next() {
            guard wireFieldKeyEquals(bytes: bytes, range: field.key, key: key, decodesEscapes: true) else { continue }
            return jsonString(field.value)
        }
        return nil
    }

    /// Returns a UUID in a form that ``WireReader/readUUID(_:)`` accepts.
    ///
    /// - Parameter key: The field to read.
    /// - Returns: The UUID, or `nil` when the field is absent or not a UUID.
    public func readUUID(_ key: StaticString) -> UUID16? {
        if isCBOR {
            guard var value = cborValue(key) else { return nil }
            return try? value.readUUID()
        }
        return readString(key).flatMap(UUID16.init(parsing:))
    }

    /// The fields that identify a Coaty object.
    ///
    /// The strings borrow the frame and are encoded as in ``readString(_:)``.
    @_spi(AxolotyProtocol)
    public struct Identity: ~Sendable {
        /// The `objectId`, or `nil` when it is absent or not a UUID.
        public fileprivate(set) var objectID: UUID16?
        /// The `coreType`, or `nil` when it is absent or not a string.
        public fileprivate(set) var coreType: ByteSlice?
        /// The `objectType`, or `nil` when it is absent or not a string.
        public fileprivate(set) var objectType: ByteSlice?
    }

    /// Reads the identifying fields in one walk.
    ///
    /// Call ``hasValidKeys()`` first. If a key repeats, the result is not defined.
    public func readIdentity() -> Identity {
        var identity = Identity()
        if isCBOR {
            _ = try? forEachCBORField { range, value in
                var value = value
                if wireFieldKeyEquals(bytes: bytes, range: range, key: "objectId", decodesEscapes: false) {
                    identity.objectID = try? value.readUUID()
                } else if wireFieldKeyEquals(bytes: bytes, range: range, key: "coreType", decodesEscapes: false) {
                    identity.coreType = try? value.readTextString()
                } else if wireFieldKeyEquals(bytes: bytes, range: range, key: "objectType", decodesEscapes: false) {
                    identity.objectType = try? value.readTextString()
                }
                return true
            }
            return identity
        }
        var fields = WireJSONFieldCursor(bytes: UnsafeBufferPointer(start: bytes, count: length))
        while let field = fields.next() {
            if wireFieldKeyEquals(bytes: bytes, range: field.key, key: "objectId", decodesEscapes: true) {
                identity.objectID = jsonString(field.value).flatMap(UUID16.init(parsing:))
            } else if wireFieldKeyEquals(bytes: bytes, range: field.key, key: "coreType", decodesEscapes: true) {
                identity.coreType = jsonString(field.value)
            } else if wireFieldKeyEquals(bytes: bytes, range: field.key, key: "objectType", decodesEscapes: true) {
                identity.objectType = jsonString(field.value)
            }
        }
        return identity
    }

    /// Borrows the complete values of several fields in one walk.
    ///
    /// Call ``hasValidKeys()`` first. If a key repeats, the result is not defined.
    ///
    /// - Parameter keys: The fields to read.
    /// - Returns: For each key its encoded value, or `nil` when the field is absent.
    public func readValues<let count: Int>(
        _ keys: InlineArray<count, StaticString>
    ) -> InlineArray<count, ByteSlice?> {
        var values = InlineArray<count, ByteSlice?>(repeating: nil)
        func store(_ key: Range<Int>, _ value: Range<Int>) {
            for index in 0..<count
            where wireFieldKeyEquals(bytes: bytes, range: key, key: keys[index], decodesEscapes: !isCBOR) {
                values[index] = ByteSlice(bytes: bytes.advanced(by: value.lowerBound), length: value.count)
            }
        }
        if isCBOR {
            _ = try? forEachCBORField { key, value in
                var end = value
                guard (try? end.skipValidatedItem()) != nil else { return false }
                store(key, value.offset..<end.offset)
                return true
            }
            return values
        }
        var fields = WireJSONFieldCursor(bytes: UnsafeBufferPointer(start: bytes, count: length))
        while let field = fields.next() { store(field.key, field.value) }
        return values
    }

    /// The content of a JSON string value, without quotes.
    private func jsonString(_ value: Range<Int>) -> ByteSlice? {
        guard value.count >= 2, bytes[value.lowerBound] == 0x22 else { return nil }
        return ByteSlice(bytes: bytes.advanced(by: value.lowerBound + 1), length: value.count - 2)
    }

    /// A reader at the value of `key`.
    private func cborValue(_ key: StaticString) -> CBORReader? {
        var match: CBORReader?
        _ = try? forEachCBORField { range, value in
            guard wireFieldKeyEquals(bytes: bytes, range: range, key: key, decodesEscapes: false) else { return true }
            match = value
            return false
        }
        return match
    }

    /// Visits each key with a reader at its value until `body` returns `false`.
    private func forEachCBORField(_ body: (Range<Int>, CBORReader) -> Bool) throws(WireDecodeError) {
        var reader = CBORReader(bytes: bytes, length: length, maximumStringLength: length)
        for _ in 0..<(try reader.readMapHeader()) {
            let key = try reader.readTextKeyRange()
            guard body(key, reader) else { return }
            try reader.skipValidatedItem()
        }
    }
}

extension WireReader {
    /// Borrows a root field that is an object with any number of fields.
    ///
    /// - Parameter key: The root field to read.
    /// - Returns: The object, or `nil` when the frame is invalid or the field
    ///   is absent or not an object.
    @_spi(AxolotyProtocol)
    public func nestedObject(_ key: StaticString) -> WireNestedObject? {
        guard fieldKind(key) == .object, let value = readField(key) else { return nil }
        return WireNestedObject(value, isCBOR: isCBOR)
    }
}

extension WireCodec {
    /// Validates one object that is not yet in a frame and borrows it.
    ///
    /// - Parameter value: One complete encoded object.
    /// - Returns: The object, or `nil` when it is malformed, exceeds the frame
    ///   limit or fails ``WireNestedObject/hasValidKeys()``.
    @_spi(AxolotyProtocol)
    public func nestedObject(validating value: ByteSlice) -> WireNestedObject? {
        guard value.length > 0, value.length <= maximumPayloadBytes else { return nil }
        let bytes = value.pointer.assumingMemoryBound(to: UInt8.self)
        switch profile {
        case .coaty3JSON:
            #if canImport(_JSONCore)
            // The failure check includes the keys.
            let buffer = UnsafeBufferPointer(start: bytes, count: value.length)
            guard nestedJSONFailure(buffer) == nil, WireJSONFieldCursor.isObject(buffer) else { return nil }
            return WireNestedObject(value, isCBOR: false)
            #else
            return nil
            #endif
        case .axoloty1CBOR:
            var reader = CBORReader(bytes: bytes, length: value.length, maximumStringLength: maximumPayloadBytes)
            guard reader.peekMajorType == 5, (try? reader.skipNestedItem()) != nil, reader.isAtEnd else { return nil }
            let object = WireNestedObject(value, isCBOR: true)
            return object.hasValidKeys() ? object : nil
        }
    }
}

#if canImport(_JSONCore)
extension WireReader {
    /// Checks one JSON value that a frame can nest.
    ///
    /// Unlike ``isValidJSONValue(_:maximumPayloadBytes:)``, this accepts an
    /// object with any number of fields. A repeated key of that object fails.
    ///
    /// - Returns: The first failure, or `nil` for a valid value.
    @_spi(AxolotyRuntimeAdapter)
    public static func nestedJSONValueFailure(_ value: ByteSlice, maximumPayloadBytes: Int) -> WireDecodeError? {
        guard value.length > 0 else { return WireDecodeError(.unexpectedEndOfInput, byteOffset: 0) }
        guard value.length <= maximumPayloadBytes else {
            return WireDecodeError(.payloadExceedsLimit, byteOffset: maximumPayloadBytes)
        }
        return nestedJSONFailure(UnsafeBufferPointer(
            start: value.pointer.assumingMemoryBound(to: UInt8.self), count: value.length
        ))
    }

    /// Counts the fields of a JSON object without validating it.
    ///
    /// Malformed input is safe, but its count has no meaning.
    ///
    /// - Returns: The number of fields, or zero when the value is not an object.
    @_spi(AxolotyRuntimeAdapter)
    public static func jsonFieldCount(_ value: ByteSlice) -> Int {
        guard value.length > 0 else { return 0 }
        let bytes = UnsafeBufferPointer(
            start: value.pointer.assumingMemoryBound(to: UInt8.self), count: value.length
        )
        guard WireJSONFieldCursor.isObject(bytes) else { return 0 }
        var fields = WireJSONFieldCursor(bytes: bytes)
        var count = 0
        while fields.next() != nil { count += 1 }
        return count
    }
}

extension WireWriter {
    /// Writes one complete JSON value that a frame nests.
    ///
    /// Unlike ``writeRawValue(_:)``, this accepts an object with any number of
    /// fields, so the result can be too large for the root of a frame.
    @_spi(AxolotyRuntimeAdapter)
    public mutating func writeNestedJSONValue(_ value: ByteSlice) throws(WireEncodeError) {
        guard value.length <= remaining else { throw .bufferOverflow }
        guard profile == .coaty3JSON,
              WireReader.nestedJSONValueFailure(value, maximumPayloadBytes: value.length) == nil else {
            throw .invalidValue
        }
        try writeTrustedValue(value)
    }
}

/// Validates one JSON value that a frame nests.
///
/// The rules are those of ``WireReader``, except that an object can have any
/// number of fields. A repeated key of the outermost object is a failure.
///
/// `@inline(never)` keeps the key table out of the stack slot of the caller.
///
/// - Parameter bytes: The complete value, not empty.
/// - Returns: The first failure, or `nil` for a valid value.
@inline(never)
func nestedJSONFailure(_ bytes: UnsafeBufferPointer<UInt8>) -> WireDecodeError? {
    var workspace = InlineWireParserWorkspace<32>()
    var check = WireJSONKeyCheck(bytes: bytes)
    return workspace.withStorage { storage -> WireDecodeError? in
        withUnsafeMutablePointer(to: &check) { keys -> WireDecodeError? in
            var scanner = WireJSONScanner(bytes: bytes, containers: storage, index: nil, elements: nil, keys: keys)
            do throws(WireDecodeError) {
                try scanner.scan()
                try keys.pointee.checkRemaining()
                return nil
            } catch {
                return error
            }
        }
    }
}
#endif

/// Walks direct fields or string elements of an already validated JSON container.
struct WireJSONFieldCursor {
    private let bytes: UnsafeBufferPointer<UInt8>
    private var offset: Int

    /// - Parameters:
    ///   - bytes: The complete object.
    ///   - offset: The start of the object, or of the quote of a direct key.
    init(bytes: UnsafeBufferPointer<UInt8>, offset: Int = 0) {
        self.bytes = bytes
        self.offset = offset
    }

    /// Whether a valid JSON value is an object.
    static func isObject(_ bytes: UnsafeBufferPointer<UInt8>) -> Bool {
        for byte in bytes where byte != 0x20 && byte != 0x09 && byte != 0x0A && byte != 0x0D { return byte == 0x7B }
        return false
    }

    /// The next key content, without quotes, and the complete value.
    mutating func next() -> (key: Range<Int>, value: Range<Int>)? {
        // Only whitespace, the opening brace or a comma precede a key.
        while offset < bytes.count, bytes[offset] != 0x22 {
            if bytes[offset] == 0x7D { return nil }
            offset += 1
        }
        let keyStart = offset + 1
        skipString()
        guard offset > keyStart else { return nil }
        let key = keyStart..<(offset - 1)
        while offset < bytes.count, bytes[offset] != 0x3A { offset += 1 }
        offset += 1
        while offset < bytes.count, isWhitespace(bytes[offset]) { offset += 1 }
        let valueStart = offset
        skipValue()
        guard offset > valueStart else { return nil }
        return (key, valueStart..<offset)
    }

    #if canImport(_JSONCore)
    /// Visits a validated array without retaining element offsets. A different
    /// element kind or an extra element invalidates all earlier matches.
    mutating func visitStrings(maximumCount: Int, _ body: (ByteSlice) -> Void) -> Bool {
        guard let base = bytes.baseAddress, bytes.first == 0x5B else { return false }
        offset = 1
        var count = 0
        while offset < bytes.count {
            let byte = bytes[offset]
            if byte == 0x5D { return offset == bytes.count - 1 }
            if isWhitespace(byte) || byte == 0x2C {
                offset += 1
                continue
            }
            guard byte == 0x22, count < maximumCount else { return false }
            let start = offset + 1
            skipString()
            body(ByteSlice(bytes: base.advanced(by: start), length: offset - start - 1))
            count += 1
        }
        return false
    }
    #endif

    private func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    private mutating func skipString() {
        guard let base = bytes.baseAddress else { return }
        let end = bytes.count
        var cursor = offset + 1
        while cursor < end {
            // The string is valid, so only a quote and a backslash matter. Do
            // not assume alignment.
            if end - cursor >= 8 {
                let word = UnsafeRawPointer(base).loadUnaligned(fromByteOffset: cursor, as: UInt64.self)
                let found = Self.quotesAndBackslashes(in: UInt64(littleEndian: word))
                guard found != 0 else {
                    cursor += 8
                    continue
                }
                cursor += found.trailingZeroBitCount / 8
            }
            let byte = base[cursor]
            cursor += byte == 0x5C ? 2 : 1
            if byte == 0x22 { break }
        }
        offset = cursor
    }

    /// Marks the high bit of each quote and backslash. Bytes above the first
    /// match can be marked by mistake, so use only the lowest mark.
    @inline(__always)
    private static func quotesAndBackslashes(in word: UInt64) -> UInt64 {
        let ones: UInt64 = 0x0101_0101_0101_0101
        let quotes = word ^ 0x2222_2222_2222_2222
        let backslashes = word ^ 0x5C5C_5C5C_5C5C_5C5C
        return (((quotes &- ones) & ~quotes) | ((backslashes &- ones) & ~backslashes)) & 0x8080_8080_8080_8080
    }

    private mutating func skipValue() {
        var depth = 0
        while offset < bytes.count {
            switch bytes[offset] {
            case 0x22:
                skipString()
                if depth == 0 { return }
                continue
            case 0x7B, 0x5B:
                depth += 1
            case 0x7D, 0x5D:
                // At depth 0 this brace closes the object after a scalar.
                guard depth > 0 else { return }
                depth -= 1
                if depth == 0 {
                    offset += 1
                    return
                }
            case 0x2C, 0x20, 0x09, 0x0A, 0x0D:
                if depth == 0 { return }
            default:
                break
            }
            offset += 1
        }
    }
}

/// Finds a repeated key among any number of JSON keys with fixed storage.
///
/// The first pass is part of the scan and keeps the first 86 keys. It compares
/// each later key with them. Each further pass starts at the first key that did
/// not fit, keeps the next 86 keys, and compares the keys after them. Together
/// the passes compare every pair.
///
/// The passes grow with the square of the key count, so ``workLimit`` bounds
/// the bytes that all passes after the first can read.
struct WireJSONKeyCheck {
    /// The limit for an unsorted CBOR map. It admits two further passes over a
    /// frame of 8 MiB, so 258 keys fit at any size. A typed value of the host
    /// runtime can have 256.
    static var workLimit: Int { CBORReader.MapKeyStarts.rescanLimit }

    private let bytes: UnsafeBufferPointer<UInt8>
    // Half the size of `Int`, for the stacks of devices. No frame reaches 4 GiB.
    private var starts = InlineArray<86, UInt32>(repeating: 0)
    private var ends = InlineArray<86, UInt32>(repeating: 0)
    // Most keys differ in the hash, so few comparisons read the keys.
    private var hashes = InlineArray<86, UInt32>(repeating: 0)
    private var held = 0
    // The quote of the first key that did not fit.
    private var next: Int?
    private var work = 0

    init(bytes: UnsafeBufferPointer<UInt8>) {
        self.bytes = bytes
    }

    /// Checks one key of the current pass.
    ///
    /// - Parameter key: The key content, without quotes.
    /// - Throws: ``WireDecodeError/Reason/duplicateField`` for a repeated key,
    ///   or ``WireDecodeError/Reason/payloadExceedsLimit`` at the work limit.
    mutating func check(_ key: Range<Int>) throws(WireDecodeError) {
        guard let base = bytes.baseAddress else { return }
        let hash = Self.hash(of: key, in: base)
        for index in 0..<held where hashes[index] == hash {
            // A peer can make long keys with one hash.
            try charge(key.count + 1, at: key.lowerBound)
            let earlier = Int(starts[index])..<Int(ends[index])
            if wireFieldKeysEqual(bytes: bytes, lhs: earlier, rhs: key, decodesEscapes: true) {
                throw WireDecodeError(.duplicateField, byteOffset: key.lowerBound)
            }
        }
        if held < starts.count {
            starts[held] = UInt32(truncatingIfNeeded: key.lowerBound)
            ends[held] = UInt32(truncatingIfNeeded: key.upperBound)
            hashes[held] = hash
            held += 1
        } else if next == nil {
            next = key.lowerBound - 1
        }
    }

    /// Runs every pass over an object that is already validated.
    mutating func checkAll() throws(WireDecodeError) {
        try pass(from: 0)
        try checkRemaining()
    }

    /// Runs the passes after the first one. The object must be valid JSON.
    mutating func checkRemaining() throws(WireDecodeError) {
        while let start = next {
            // Charge the whole pass first, so that no byte is read for free.
            try charge(bytes.count - start, at: start)
            next = nil
            held = 0
            try pass(from: start)
        }
    }

    private mutating func pass(from start: Int) throws(WireDecodeError) {
        var fields = WireJSONFieldCursor(bytes: bytes, offset: start)
        while let field = fields.next() { try check(field.key) }
    }

    private mutating func charge(_ cost: Int, at offset: Int) throws(WireDecodeError) {
        guard cost <= Self.workLimit - work else {
            throw WireDecodeError(.payloadExceedsLimit, byteOffset: offset)
        }
        work += cost
    }

    // Hashes the decoded text, because an escape can spell the same key.
    private static func hash(of key: Range<Int>, in bytes: UnsafePointer<UInt8>) -> UInt32 {
        var cursor = WireKeyCursor(bytes: UnsafeRawPointer(bytes), range: key, decodesEscapes: true)
        var hash: UInt32 = 0x811C_9DC5
        while let scalar = cursor.nextScalar() { hash = (hash ^ scalar) &* 0x0100_0193 }
        return hash
    }
}
