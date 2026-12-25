// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire

#if canImport(_JSONCore)
private enum PredicateScratchLimits {
    // Predicate string ordering and matching have a separate measured scalar
    // bound. Equality has none.
    // Overflow is a deterministic non-match, never truncation.
    static let scalarCapacity = 512
}

/// Internal, bounded JSON matching operations used by ``ObjectPredicate``.
enum ObjectPredicateMatcher {
    // Both operands come from validated object or predicate storage. Reuse
    // each slice's exact bound when walking its nested values.
    private static func reader(_ value: ByteSlice) -> WireValueReader {
        WireValueReader(value, maximumPayloadBytes: value.length)
    }

    private static func readScalars(_ value: ByteSlice, into storage: inout InlineArray<512, UInt32>) -> Int? {
        var count = 0
        do throws(WireDecodeError) {
            try reader(value).withStringScalars { scalar in
                if count < PredicateScratchLimits.scalarCapacity { storage[count] = scalar }
                count += 1
            }
        } catch { return nil }
        return count <= PredicateScratchLimits.scalarCapacity ? count : nil
    }

    static func compareStrings(_ lhs: ByteSlice, _ rhs: ByteSlice) -> Int? {
        var left = InlineArray<512, UInt32>(repeating: 0)
        var right = InlineArray<512, UInt32>(repeating: 0)
        guard let lc = readScalars(lhs, into: &left), let rc = readScalars(rhs, into: &right) else { return nil }
        for index in 0..<min(lc, rc) where left[index] != right[index] { return left[index] < right[index] ? -1 : 1 }
        return lc == rc ? 0 : (lc < rc ? -1 : 1)
    }

    static func jsonEqual(_ lhs: ByteSlice, _ rhs: ByteSlice, _ exceeded: inout Bool) -> Bool {
        let left = lhs.wireValueKind; let right = rhs.wireValueKind
        if left == .number && right == .number { return PredicateDecimalComparison.compare(lhs, rhs) == 0 }
        if left != right { return false }
        // Equality decodes both strings side by side and needs no scratch storage.
        if left == .string { return lhs.semanticEquals(rhs) }
        if left == .object { return objectEqual(lhs, rhs, &exceeded) }
        if left == .array { return arrayEqual(lhs, rhs, &exceeded) }
        return lhs == rhs
    }

    private static func objectEqual(_ lhs: ByteSlice, _ rhs: ByteSlice, _ exceeded: inout Bool) -> Bool {
        guard var left = PredicateValueCursor(fieldsOf: lhs), let right = PredicateValueCursor(fieldsOf: rhs) else {
            exceeded = true
            return false
        }
        var result = true
        var unmatchedCount = 0
        var counter = right
        while counter.nextField() != nil { unmatchedCount += 1 }
        while let (key, leftValue) = left.nextField() {
            var candidates = right
            var isFound = false
            while !isFound, let (candidateKey, rightValue) = candidates.nextField() {
                guard key.semanticEquals(candidateKey) else { continue }
                isFound = true
                if !jsonEqual(leftValue, rightValue, &exceeded) { result = false }
            }
            if !isFound { result = false }
            unmatchedCount -= 1
        }
        return result && unmatchedCount == 0
    }

    private static func arrayEqual(_ lhs: ByteSlice, _ rhs: ByteSlice, _ exceeded: inout Bool) -> Bool {
        // Check both arrays even if the first is empty. An array that is too
        // long must never look like an empty one.
        guard var left = PredicateValueCursor(elementsOf: lhs), var right = PredicateValueCursor(elementsOf: rhs) else {
            exceeded = true
            return false
        }
        while let leftElement = left.next() {
            guard let rightElement = right.next(), jsonEqual(rightElement, leftElement, &exceeded) else { return false }
        }
        return right.next() == nil
    }

    static func jsonContains(_ lhs: ByteSlice, _ rhs: ByteSlice, _ exceeded: inout Bool) -> Bool {
        let rightKind = rhs.wireValueKind
        // Only a top-level array accepts a primitive operand.
        if lhs.wireValueKind == .array && rightKind != .array && rightKind != .object {
            return hasEqualElement(lhs, rhs, &exceeded)
        }
        return PredicateContainment.contains(lhs, rhs, &exceeded)
    }

    private static func hasEqualElement(_ lhs: ByteSlice, _ wanted: ByteSlice, _ exceeded: inout Bool) -> Bool {
        guard var candidates = PredicateValueCursor(elementsOf: lhs) else {
            exceeded = true
            return false
        }
        while let candidate = candidates.next() {
            if jsonEqual(candidate, wanted, &exceeded) { return true }
        }
        return false
    }

    static func jsonIn(_ value: ByteSlice, _ values: ByteSlice, _ exceeded: inout Bool) -> Bool {
        hasEqualElement(values, value, &exceeded)
    }

    /// Matches a Coaty LIKE pattern. A string that exceeds the scalar limit
    /// does not match.
    static func wildcard(_ value: ByteSlice, _ pattern: ByteSlice) -> Bool {
        var text = InlineArray<512, UInt32>(repeating: 0)
        var pat = InlineArray<512, UInt32>(repeating: 0)
        guard let tc = readScalars(value, into: &text), let pc = readScalars(pattern, into: &pat) else { return false }
        var ti = 0; var pi = 0; var star = -1; var mark = 0
        while ti < tc {
            // Coaty LIKE uses backslash as the escape character. The wire
            // decoder intentionally leaves that scalar in the pattern, so a
            // JSON `\\\\%` sequence reaches this branch as `\\%` and the
            // percent is matched literally rather than becoming a wildcard.
            if pi + 1 < pc, pat[pi] == 0x5C {
                if pat[pi + 1] == text[ti] { ti += 1; pi += 2; continue }
            } else if pi < pc, pat[pi] == 0x25 {
                // Test the wildcard before the literal: the text can contain
                // a percent sign too.
                star = pi; pi += 1; mark = ti; continue
            } else if pi < pc && (pat[pi] == text[ti] || pat[pi] == 0x5F) {
                ti += 1; pi += 1; continue
            }
            if star >= 0 { pi = star + 1; mark += 1; ti = mark }
            else { return false }
        }
        while pi < pc {
            guard pat[pi] == 0x25 else { return false }
            pi += 1
        }
        return true
    }
}
#endif
