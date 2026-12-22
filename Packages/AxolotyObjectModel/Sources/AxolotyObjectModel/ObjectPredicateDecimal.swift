// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire

/// The comparison seam used by predicate evaluation for exact JSON numbers.
///
/// The comparison reads both lexemes in place. It converts nothing to `Double`
/// and copies no digits, so a number of any length that a frame can carry
/// compares exactly and in linear time.
enum PredicateDecimalComparison {
    /// Orders two validated JSON number lexemes.
    ///
    /// - Returns: `-1`, `0`, or `1` when `lhs` is less than, equal to, or
    ///   greater than `rhs`.
    static func compare(_ lhs: ByteSlice, _ rhs: ByteSlice) -> Int {
        let left = DecimalLexeme(lhs)
        let right = DecimalLexeme(rhs)
        if left.sign != right.sign { return left.sign < right.sign ? -1 : 1 }
        guard left.sign != 0 else { return 0 }
        let position = comparePositions(left, right)
        return left.sign * (position != 0 ? position : compareSignificands(left, right))
    }

    /// Orders the decimal positions of two nonzero numbers.
    ///
    /// Exponents have no length limit, so this folds the difference of the two
    /// exponents from the most significant digit. A difference that reaches
    /// `decided` can no longer change sign: each later digit multiplies it by
    /// ten and moves it by at most 18, and an offset is limited by the length
    /// of its lexeme.
    private static func comparePositions(_ left: DecimalLexeme, _ right: DecimalLexeme) -> Int {
        let decided: Int64 = 1 << 40
        var difference: Int64 = 0
        var place = max(left.exponentCount, right.exponentCount)
        while place > 0 {
            difference = difference * 10 + left.exponentDigit(place) - right.exponentDigit(place)
            if difference >= decided { return 1 }
            if difference <= -decided { return -1 }
            place -= 1
        }
        difference += left.offset - right.offset
        return difference == 0 ? 0 : (difference < 0 ? -1 : 1)
    }

    /// Orders two significands that start at the same decimal position. The
    /// shorter one continues with zeros.
    private static func compareSignificands(_ left: DecimalLexeme, _ right: DecimalLexeme) -> Int {
        var leftIndex = left.firstSignificantIndex
        var rightIndex = right.firstSignificantIndex
        while true {
            let leftDigit = left.nextSignificandDigit(&leftIndex)
            let rightDigit = right.nextSignificandDigit(&rightIndex)
            if leftDigit == nil && rightDigit == nil { return 0 }
            let difference = Int(leftDigit ?? 0) - Int(rightDigit ?? 0)
            if difference != 0 { return difference < 0 ? -1 : 1 }
        }
    }
}

/// A borrowed JSON number, read as `sign * 0.d1d2d3... * 10^(exponent + offset)`
/// where `d1` is the first nonzero digit.
private struct DecimalLexeme {
    let raw: ByteSlice
    /// `-1`, `0`, or `1`. Every spelling of zero has the sign `0`.
    let sign: Int
    /// The byte index of `d1`.
    let firstSignificantIndex: Int
    /// The count of integer digits minus the count of digits before `d1`.
    let offset: Int64
    /// The count of exponent digits without leading zeros.
    let exponentCount: Int
    private let exponentEnd: Int
    private let exponentNegative: Bool

    init(_ raw: ByteSlice) {
        self.raw = raw
        let negative = raw.byte(at: 0) == UInt8(ascii: "-")
        var index = negative ? 1 : 0
        var digitCount: Int64 = 0
        var integerDigitCount: Int64?
        var firstIndex: Int?
        var digitsBeforeFirst: Int64 = 0
        while let byte = raw.byte(at: index) {
            if byte == UInt8(ascii: ".") {
                integerDigitCount = digitCount
            } else if let digit = Self.digit(byte) {
                if digit != 0 && firstIndex == nil {
                    firstIndex = index
                    digitsBeforeFirst = digitCount
                }
                digitCount += 1
            } else {
                break
            }
            index += 1
        }
        firstSignificantIndex = firstIndex ?? index
        sign = firstIndex == nil ? 0 : (negative ? -1 : 1)
        offset = (integerDigitCount ?? digitCount) - digitsBeforeFirst

        var isExponentNegative = false
        var exponentStart = index
        if let marker = raw.byte(at: index), marker == UInt8(ascii: "e") || marker == UInt8(ascii: "E") {
            index += 1
            if let byte = raw.byte(at: index), byte == UInt8(ascii: "-") || byte == UInt8(ascii: "+") {
                isExponentNegative = byte == UInt8(ascii: "-")
                index += 1
            }
            while raw.byte(at: index) == UInt8(ascii: "0") { index += 1 }
            exponentStart = index
            while let byte = raw.byte(at: index), Self.digit(byte) != nil { index += 1 }
        }
        exponentNegative = isExponentNegative
        exponentEnd = index
        exponentCount = index - exponentStart
    }

    /// The signed exponent digit at a one-based place from the right, or zero
    /// to the left of the exponent.
    func exponentDigit(_ place: Int) -> Int64 {
        guard place <= exponentCount, let byte = raw.byte(at: exponentEnd - place), let digit = Self.digit(byte) else {
            return 0
        }
        return exponentNegative ? -Int64(digit) : Int64(digit)
    }

    /// Reads the significand digit at `index`, skips the decimal point, and
    /// advances. Returns `nil` after the last digit.
    func nextSignificandDigit(_ index: inout Int) -> UInt8? {
        if raw.byte(at: index) == UInt8(ascii: ".") { index += 1 }
        guard let byte = raw.byte(at: index), let digit = Self.digit(byte) else { return nil }
        index += 1
        return digit
    }

    private static func digit(_ byte: UInt8) -> UInt8? {
        byte >= UInt8(ascii: "0") && byte <= UInt8(ascii: "9") ? byte - UInt8(ascii: "0") : nil
    }
}
