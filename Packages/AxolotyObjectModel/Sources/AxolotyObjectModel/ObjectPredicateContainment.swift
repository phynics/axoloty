// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire

#if canImport(_JSONCore)
/// Recursive containment as in CoatyJS `contains`.
///
/// - An array contains an array if each operand element is contained in some
///   value element.
/// - An object contains an object if it has each operand property and its value
///   contains the operand's value.
/// - Other values must be equal.
///
/// Recursion follows the nesting of both values, which the tokenizer bounds.
enum PredicateContainment {
    /// Tests containment and reports in `exceeded` that a limit left it undecided.
    /// A result of `true` is always proven.
    static func contains(_ value: ByteSlice, _ operand: ByteSlice, _ exceeded: inout Bool) -> Bool {
        var work = ContainmentWork()
        let result = contains(value, operand, &work)
        if work.exceeded { exceeded = true }
        return result
    }

    private static func contains(_ value: ByteSlice, _ operand: ByteSlice, _ work: inout ContainmentWork) -> Bool {
        switch (value.wireValueKind, operand.wireValueKind) {
        case (.array, .array): return arrayContains(value, operand, &work)
        case (.object, .object): return objectContains(value, object: operand, &work)
        case (.object, .array): return objectContains(value, array: operand, &work)
        case (.array, _), (.object, _), (_, .array), (_, .object): return false
        default:
            guard work.spend(value.length + operand.length) else { return false }
            return ObjectPredicateMatcher.jsonEqual(value, operand, &work.exceeded)
        }
    }

    private static func arrayContains(_ value: ByteSlice, _ operand: ByteSlice, _ work: inout ContainmentWork) -> Bool {
        guard work.spendVisit(of: operand) else { return false }
        guard var wantedElements = PredicateValueCursor(elementsOf: operand) else {
            work.exceeded = true
            return false
        }
        while let wanted = wantedElements.next() {
            guard anyElement(of: value, contains: wanted, &work) else { return false }
        }
        return true
    }

    private static func anyElement(
        of value: ByteSlice, contains wanted: ByteSlice, _ work: inout ContainmentWork
    ) -> Bool {
        guard work.spendVisit(of: value) else { return false }
        guard var candidates = PredicateValueCursor(elementsOf: value) else {
            work.exceeded = true
            return false
        }
        while let candidate = candidates.next() {
            if contains(candidate, wanted, &work) { return true }
        }
        return false
    }

    private static func objectContains(
        _ value: ByteSlice, object operand: ByteSlice, _ work: inout ContainmentWork
    ) -> Bool {
        guard work.spendVisit(of: operand) else { return false }
        guard var wantedFields = PredicateValueCursor(fieldsOf: operand) else {
            work.exceeded = true
            return false
        }
        while let (key, wanted) = wantedFields.nextField() {
            guard property(of: value, contains: wanted, &work, matching: { key.semanticEquals($0) }) else { return false }
        }
        return true
    }

    /// An array is an object with its indexes as keys, as in JavaScript.
    private static func objectContains(
        _ value: ByteSlice, array operand: ByteSlice, _ work: inout ContainmentWork
    ) -> Bool {
        guard work.spendVisit(of: operand) else { return false }
        guard var wantedElements = PredicateValueCursor(elementsOf: operand) else {
            work.exceeded = true
            return false
        }
        var index = 0
        while let wanted = wantedElements.next() {
            guard property(of: value, contains: wanted, &work, matching: { arrayIndex($0) == index }) else { return false }
            index += 1
        }
        return true
    }

    /// Tests whether the property that `isWantedKey` selects contains `wanted`.
    private static func property(
        of value: ByteSlice, contains wanted: ByteSlice, _ work: inout ContainmentWork,
        matching isWantedKey: (ByteSlice) -> Bool
    ) -> Bool {
        guard work.spendVisit(of: value) else { return false }
        guard var candidates = PredicateValueCursor(fieldsOf: value) else {
            work.exceeded = true
            return false
        }
        while let (key, candidate) = candidates.nextField() {
            if isWantedKey(key) { return contains(candidate, wanted, &work) }
        }
        return false
    }

    /// Reads a key as an array index without leading zeros. Three digits are
    /// enough for each element that a visit can return.
    private static func arrayIndex(_ key: ByteSlice) -> Int? {
        var index = 0
        var digitCount = 0
        var isIndex = true
        do throws(WireDecodeError) {
            try reader(key).withStringScalars { scalar in
                let hasLeadingZero = digitCount > 0 && index == 0
                guard isIndex, digitCount < 3, !hasLeadingZero, scalar >= 0x30, scalar <= 0x39 else {
                    isIndex = false
                    return
                }
                index = index * 10 + Int(scalar - 0x30)
                digitCount += 1
            }
        } catch { return nil }
        return isIndex && digitCount > 0 ? index : nil
    }

    private static func reader(_ value: ByteSlice) -> WireValueReader {
        WireValueReader(value, maximumPayloadBytes: value.length)
    }
}

/// The work that one containment test may still do.
///
/// A peer chooses both values, and each nested pair is read again, so the depth
/// limit alone allows too much work. Two flat arrays of 2,048 bytes always fit.
private struct ContainmentWork {
    /// The bytes that may still be read or compared.
    private var remaining = 1 << 22
    /// Whether a limit left a part of the test undecided.
    var exceeded = false

    /// Pays for one read of an array or object. The fixed part covers the
    /// element index, which costs the same for a short value.
    mutating func spendVisit(of value: ByteSlice) -> Bool {
        spend(value.length + 256)
    }

    /// Takes `cost` from the budget. After a failure, nothing more fits.
    mutating func spend(_ cost: Int) -> Bool {
        guard cost <= remaining else {
            remaining = 0
            exceeded = true
            return false
        }
        remaining -= cost
        return true
    }
}
#endif
