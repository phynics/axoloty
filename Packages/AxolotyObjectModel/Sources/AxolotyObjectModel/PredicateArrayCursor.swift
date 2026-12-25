// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire

#if canImport(_JSONCore)
/// Walks the elements of a validated JSON array one after the other.
///
/// Comparisons of nested arrays keep one or two cursors per level on the stack.
/// An index of all elements would take several kilobytes on each level.
struct PredicateArrayCursor {
    /// A longer array is not compared, as documented for filters.
    static let maximumElements = 512

    private let bytes: UnsafeRawPointer
    private let length: Int
    private var position = 1

    /// Creates a cursor, or returns `nil` if `value` is not an array that a
    /// filter can read.
    ///
    /// - Parameter value: Validated JSON that outlives the cursor.
    init?(_ value: ByteSlice) {
        guard value.wireValueKind == .array else { return nil }
        bytes = value.withBytes { pointer, _ in pointer }
        length = value.length
        var counter = self
        for _ in 0..<Self.maximumElements where counter.next() == nil { return }
        guard counter.next() == nil else { return nil }
    }

    /// Returns the next element without the whitespace around it.
    mutating func next() -> ByteSlice? {
        while position < length, isSpace(byte(position)) || byte(position) == 0x2C { position += 1 }
        guard position < length, byte(position) != 0x5D else { return nil }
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
                case 0x2C where depth == 0: break scan
                default: break
                }
            }
            position += 1
            if !isSpace(current) || isInString { end = min(position, length) }
        }
        return ByteSlice(bytes: bytes.advanced(by: start).assumingMemoryBound(to: UInt8.self), length: end - start)
    }

    private func byte(_ index: Int) -> UInt8 { bytes.load(fromByteOffset: index, as: UInt8.self) }

    private func isSpace(_ byte: UInt8) -> Bool { byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D }
}
#endif
