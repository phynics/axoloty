// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire

#if canImport(_JSONCore)
/// Walks the values in a validated JSON array or object one after the other.
/// In an object, each key comes before its value.
///
/// Comparisons of nested values keep one or two cursors per level on the stack.
/// An index of all elements or fields would take several kilobytes on each level.
struct PredicateValueCursor {
    /// A longer array is not compared, as documented for filters.
    static let maximumElements = 512

    private let bytes: UnsafeRawPointer
    private let length: Int
    private var position = 1

    /// Creates a cursor for the elements, or returns `nil` if `value` is not an
    /// array that a filter can read.
    ///
    /// - Parameter value: Validated JSON that outlives the cursor.
    init?(elementsOf value: ByteSlice) {
        guard value.wireValueKind == .array else { return nil }
        self.init(unchecked: value)
        var counter = self
        for _ in 0..<Self.maximumElements where counter.next() == nil { return }
        guard counter.next() == nil else { return nil }
    }

    /// Creates a cursor for the keys and values, or returns `nil` if `value` is
    /// not an object that a filter can read.
    ///
    /// - Parameter value: Validated JSON that outlives the cursor.
    init?(fieldsOf value: ByteSlice) {
        guard Self.isReadableObject(value) else { return nil }
        self.init(unchecked: value)
    }

    private init(unchecked value: ByteSlice) {
        bytes = value.withBytes { pointer, _ in pointer }
        length = value.length
    }

    // The field index is large. This function ends, and frees its stack, before
    // a comparison goes one level deeper.
    @inline(never)
    private static func isReadableObject(_ value: ByteSlice) -> Bool {
        do throws(WireDecodeError) {
            try WireValueReader(value, maximumPayloadBytes: value.length).withObjectFields { _ in }
            return true
        } catch { return false }
    }

    /// Returns the next key and its value. Use it only with `init(fieldsOf:)`.
    mutating func nextField() -> (key: ByteSlice, value: ByteSlice)? {
        guard let key = next(), let value = next() else { return nil }
        return (key, value)
    }

    /// Returns the next value without the whitespace around it.
    mutating func next() -> ByteSlice? {
        while position < length, isSpace(byte(position)) || isSeparator(byte(position)) { position += 1 }
        guard position < length, byte(position) != 0x5D, byte(position) != 0x7D else { return nil }
        let start = position
        var end = position
        var depth = 0
        var isInString = false
        scan: while position < length {
            let current = byte(position)
            if isInString {
                if current == 0x5C { position += 1 } else if current == 0x22 { isInString = false }
            } else {
                switch current {
                case 0x22: isInString = true
                case 0x5B, 0x7B: depth += 1
                case 0x5D, 0x7D:
                    if depth == 0 { break scan }
                    depth -= 1
                case 0x2C where depth == 0, 0x3A where depth == 0: break scan
                default: break
                }
            }
            position += 1
            if !isSpace(current) || isInString { end = min(position, length) }
        }
        return ByteSlice(bytes: bytes.advanced(by: start).assumingMemoryBound(to: UInt8.self), length: end - start)
    }

    private func byte(_ index: Int) -> UInt8 { bytes.load(fromByteOffset: index, as: UInt8.self) }

    // A comma, or the colon between a key and its value.
    private func isSeparator(_ byte: UInt8) -> Bool { byte == 0x2C || byte == 0x3A }

    private func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D }
}
#endif
