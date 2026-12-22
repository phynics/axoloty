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
        var leftCount = 0; var result = true
        do throws(WireDecodeError) { try reader(lhs).withObjectFields { left in
            leftCount += 1; var found = false
            left.withBorrowedKey { key in
                do throws(WireDecodeError) { try reader(rhs).withObjectFields { right in right.withBorrowedKey { rightKey in
                    if key.semanticEquals(rightKey) {
                        right.withBorrowedValue { rv in left.withBorrowedValue { lv in
                            rv.withBorrowedByteSlice { rightBytes in
                                lv.withBorrowedByteSlice { leftBytes in found = jsonEqual(leftBytes, rightBytes, &exceeded) }
                            }
                        } }
                    }
                } } } catch { exceeded = true; result = false }
            }
            if !found { result = false }
        }; if result { var rightCount = 0; try reader(rhs).withObjectFields { _ in rightCount += 1 }; if rightCount != leftCount { result = false } } } catch { exceeded = true; return false }
        return result
    }

    private static func arrayEqual(_ lhs: ByteSlice, _ rhs: ByteSlice, _ exceeded: inout Bool) -> Bool {
        // Check both arrays even if the first is empty. An element-index
        // overflow on the second must never look like an empty array.
        var count = 0
        var index = 0
        var equal = true
        do throws(WireDecodeError) {
            try reader(rhs).withArrayElements { _ in count += 1 }
            try reader(lhs).withArrayElements { element in
                if equal { equal = index < count && arrayElementEquals(rhs, at: index, to: element, &exceeded) }
                index += 1
            }
        } catch {
            exceeded = true
            return false
        }
        return equal && index == count
    }

    static func jsonContains(_ lhs: ByteSlice, _ rhs: ByteSlice, _ exceeded: inout Bool) -> Bool {
        let leftKind = lhs.wireValueKind; let rightKind = rhs.wireValueKind
        if leftKind == .string && rightKind == .string { return stringContains(lhs, rhs, &exceeded) }
        if leftKind == .object && rightKind == .object { return objectContains(lhs, rhs, &exceeded) }
        if leftKind == .array {
            if rightKind == .array {
                var result = true
                do throws(WireDecodeError) {
                    try reader(rhs).withArrayElements { requested in
                        if !arrayContains(lhs, requested, &exceeded) { result = false }
                    }
                } catch {
                    exceeded = true
                    return false
                }
                return result
            }
            return arrayContains(lhs, rhs, &exceeded)
        }
        return jsonEqual(lhs, rhs, &exceeded)
    }

    private static func objectContains(_ lhs: ByteSlice, _ rhs: ByteSlice, _ exceeded: inout Bool) -> Bool {
        var result = true
        do throws(WireDecodeError) { try reader(rhs).withObjectFields { wanted in wanted.withBorrowedKey { key in
            var found = false
            do throws(WireDecodeError) { try reader(lhs).withObjectFields { candidate in candidate.withBorrowedKey { candidateKey in
                if key.semanticEquals(candidateKey) {
                    candidate.withBorrowedValue { cv in wanted.withBorrowedValue { wv in
                        cv.withBorrowedByteSlice { candidateBytes in wv.withBorrowedByteSlice { wantedBytes in
                            found = jsonContains(candidateBytes, wantedBytes, &exceeded)
                        } }
                    } }
                }
            } } } catch { exceeded = true }
            if !found { result = false }
        } } } catch { exceeded = true; return false }
        return result
    }

    private static func arrayContains(_ lhs: ByteSlice, _ wanted: ByteSlice, _ exceeded: inout Bool) -> Bool {
        var found = false
        do throws(WireDecodeError) {
            try reader(lhs).withArrayElements { candidate in
                if jsonEqual(candidate, wanted, &exceeded) { found = true }
            }
        } catch { exceeded = true }
        return found
    }

    static func jsonIn(_ value: ByteSlice, _ values: ByteSlice, _ exceeded: inout Bool) -> Bool {
        arrayContains(values, value, &exceeded)
    }

    private static func arrayElementEquals(
        _ value: ByteSlice, at target: Int, to wanted: ByteSlice, _ exceeded: inout Bool
    ) -> Bool {
        var index = 0
        var result = false
        do throws(WireDecodeError) {
            try reader(value).withArrayElements { element in
                if index == target { result = jsonEqual(element, wanted, &exceeded) }
                index += 1
            }
        } catch { exceeded = true }
        return result
    }

    private static func stringContains(_ value: ByteSlice, _ part: ByteSlice, _ exceeded: inout Bool) -> Bool {
        var text = InlineArray<512, UInt32>(repeating: 0)
        var wanted = InlineArray<512, UInt32>(repeating: 0)
        guard let textCount = readScalars(value, into: &text), let wantedCount = readScalars(part, into: &wanted) else {
            exceeded = true
            return false
        }
        guard wantedCount <= textCount else { return false }
        for start in 0...(textCount - wantedCount) {
            var matches = true
            for index in 0..<wantedCount where text[start + index] != wanted[index] {
                matches = false
                break
            }
            if matches { return true }
        }
        return false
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
