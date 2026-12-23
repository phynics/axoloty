// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// Collects the digits of a JSON number and rounds the number once.
///
/// All arithmetic uses fixed-size integers, so host and firmware give the same
/// result.
struct JSONDecimal {
    /// The digits up to the last nonzero digit.
    private var significand: UInt64 = 0
    /// The zeros after the last nonzero digit.
    private var pendingZeros = 0
    private var fractionDigits = 0
    private var hasOverflowed = false

    /// Appends the next digit before the decimal point.
    mutating func appendIntegerDigit(_ digit: UInt8) {
        guard digit != 0 else {
            if significand != 0 { pendingZeros += 1 }
            return
        }
        while pendingZeros > 0, !hasOverflowed {
            shiftIn(0)
            pendingZeros -= 1
        }
        shiftIn(digit)
    }

    /// Appends the next digit after the decimal point.
    mutating func appendFractionDigit(_ digit: UInt8) {
        fractionDigits += 1
        appendIntegerDigit(digit)
    }

    /// Returns the nearest `Double`, with ties to even.
    ///
    /// - Parameter writtenExponent: The exponent after `e` in the number, or zero.
    /// - Returns: `nil` when the number is zero, or when it is not
    ///   `m * 10^e` with an integer `m` below 2^64 and `e` in `-31...27`.
    func nearestDouble(writtenExponent: Int) -> Double? {
        guard significand != 0, !hasOverflowed else { return nil }
        var scaled = significand
        var exponent = writtenExponent - fractionDigits + pendingZeros
        while exponent > 27 {
            let (next, overflow) = scaled.multipliedReportingOverflow(by: 10)
            guard !overflow else { return nil }
            scaled = next
            exponent -= 1
        }
        guard exponent >= -31 else { return nil }
        return Self.round(scaled, exponent: exponent)
    }

    private mutating func shiftIn(_ digit: UInt8) {
        let (shifted, shiftOverflow) = significand.multipliedReportingOverflow(by: 10)
        let (next, digitOverflow) = shifted.addingReportingOverflow(UInt64(digit))
        hasOverflowed = hasOverflowed || shiftOverflow || digitOverflow
        significand = next
    }

    /// Rounds `significand * 10^exponent` for a nonzero significand and an
    /// exponent in `-31...27`.
    ///
    /// The product with 5^27 fits in 128 bits. The quotient by 5^31 keeps at
    /// least 55 bits, and `isInexact` records a discarded remainder.
    private static func round(_ significand: UInt64, exponent: Int) -> Double {
        // The number is `limbs * 2^binaryExponent`, with the lowest limb first.
        var limbs = InlineArray<4, UInt32>(repeating: 0)
        var binaryExponent = exponent
        var isInexact = false
        if exponent >= 0 {
            limbs[0] = UInt32(truncatingIfNeeded: significand)
            limbs[1] = UInt32(truncatingIfNeeded: significand >> 32)
            for _ in 0..<exponent { multiplyByFive(&limbs) }
        } else {
            let shift = significand.leadingZeroBitCount
            let normalized = significand << shift
            limbs[2] = UInt32(truncatingIfNeeded: normalized)
            limbs[3] = UInt32(truncatingIfNeeded: normalized >> 32)
            binaryExponent -= 64 + shift
            for _ in 0..<(-exponent) {
                let hasRemainder = divideByFive(&limbs)
                isInexact = isInexact || hasRemainder
            }
        }

        // Move the highest set bit to bit 63 of `high`.
        var high = UInt64(limbs[3]) << 32 | UInt64(limbs[2])
        var low = UInt64(limbs[1]) << 32 | UInt64(limbs[0])
        if high == 0 {
            high = low
            low = 0
            binaryExponent -= 64
        }
        let leadingZeros = high.leadingZeroBitCount
        high = (high << leadingZeros) | (low >> (64 - leadingZeros))
        low <<= leadingZeros
        binaryExponent -= leadingZeros

        // Keep 53 bits. The other 11 bits, `low` and `isInexact` decide the rounding.
        var mantissa = high >> 11
        let discarded = high & 0x7FF
        let isAboveHalf = discarded > 0x400 || (discarded == 0x400 && (low != 0 || isInexact))
        if isAboveHalf || (discarded == 0x400 && mantissa & 1 == 1) { mantissa += 1 }

        // The leading mantissa bit adds one to the exponent field, and a carry
        // from the rounding adds one more. The result is never subnormal or infinite.
        let exponentField = UInt64(binaryExponent + 127 + 1023 - 1)
        return Double(bitPattern: (exponentField << 52) + mantissa)
    }

    private static func multiplyByFive(_ limbs: inout InlineArray<4, UInt32>) {
        var carry: UInt64 = 0
        for index in 0..<4 {
            let product = UInt64(limbs[index]) * 5 + carry
            limbs[index] = UInt32(truncatingIfNeeded: product)
            carry = product >> 32
        }
    }

    /// Divides in place and returns whether a remainder was discarded.
    private static func divideByFive(_ limbs: inout InlineArray<4, UInt32>) -> Bool {
        var remainder: UInt64 = 0
        var index = 4
        while index > 0 {
            index -= 1
            let dividend = remainder << 32 | UInt64(limbs[index])
            // Without `%`, 32-bit firmware needs only one 64-bit division helper.
            let quotient = dividend / 5
            limbs[index] = UInt32(truncatingIfNeeded: quotient)
            remainder = dividend - quotient * 5
        }
        return remainder != 0
    }
}
