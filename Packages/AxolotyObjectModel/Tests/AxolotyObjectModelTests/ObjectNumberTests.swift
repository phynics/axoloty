// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
import AxolotyWire
@testable import AxolotyObjectModel

/// `Double(String)` rounds to the nearest value and is the reference here.
@Suite("JSON number to Double")
struct ObjectNumberTests {
    @Test("a decimal decodes to the nearest Double", arguments: [
        "1.14", "1.36", "1.39", "1.57", "2.28", "0.30000000000000004", "1e-27",
        // Exact ties go to the even neighbour, and one more digit decides otherwise.
        "9007199254740991", "9007199254740992", "9007199254740993", "9007199254740995",
        "9007199254740993.001", "9007199254740992.999", "4503599627370496.5", "4503599627370497.5",
        // The longest significands, at both ends of the exponent range.
        "9999999999999999999", "18446744073709551615",
        "18446744073709551615e27", "18446744073709551615e-31", "1e27", "1e46",
        // Only the discarded remainder of the division shows that this is above a tie.
        "611554e-31",
        "123456789012345680000", "6.02214076e23", "1.602176634E-19", "99.999", "0.001e+3",
    ])
    func decimalDecodesToTheNearestDouble(text: String) throws {
        let expected = try #require(Double(text))
        #expect(decodedDouble(text)?.bitPattern == expected.bitPattern)
        #expect(decodedDouble("-" + text)?.bitPattern == (-expected).bitPattern)
    }

    @Test("every value with two or three decimals below 100 is exact")
    func shortDecimalsAreExact() {
        let hundredths = (0..<10_000).map { decimalText($0, scale: 100, digits: 2) }
        let thousandths = (0..<100_000).map { decimalText($0, scale: 1_000, digits: 3) }
        #expect(misread(hundredths) == [])
        #expect(misread(thousandths) == [])
    }

    @Test("the shortest text of a Double decodes to the same Double")
    func shortestTextRoundTrips() {
        // Between 2^-49 and 2^144, even 17 digits stay in the exact range.
        var generator = SplitMix64(state: 1205)
        var failures: [String] = []
        for _ in 0..<20_000 {
            let sign = generator.next() & (1 << 63)
            let exponent = UInt64(1023 - 49) + generator.next() % 193
            let fraction = generator.next() & ((1 << 52) - 1)
            let value = Double(bitPattern: sign | (exponent << 52) | fraction)
            let text = String(value)
            if decodedDouble(text)?.bitPattern != value.bitPattern { failures.append(text) }
        }
        #expect(failures == [])
    }

    @Test("trailing zeros do not change the result", arguments: [
        ("1.1400000000000000000000", 1.14), ("1.3600000000000000000000e0", 1.36),
        ("11400000000000000000000000e-25", 1.14), ("0.00000000000000000000000000114e27", 1.14),
        ("114000000000000000000000", 1.14e23),
    ])
    func trailingZerosDoNotChangeTheResult(text: String, expected: Double) {
        #expect(decodedDouble(text)?.bitPattern == expected.bitPattern)
    }

    @Test("zero keeps its sign", arguments: ["0", "0.0", "0.000e5", "0e-20"])
    func zeroKeepsItsSign(text: String) {
        #expect(decodedDouble(text)?.bitPattern == Double.zero.bitPattern)
        #expect(decodedDouble("-" + text)?.bitPattern == (-Double.zero).bitPattern)
    }

    @Test("invalid and unrepresentable numbers have no Double", arguments: [
        "01", "-", "1.", ".5", "1e", "+1", "1e309", "-1e309", "1e1025", "1e-1025", "0e1025", "1e-400",
    ])
    func unrepresentableNumbersHaveNoDouble(text: String) {
        #expect(decodedDouble(text) == nil)
    }

    @Test("numbers outside the exact range stay close", arguments: [
        "1.2345678901234567e-40", "1e100", "3.141592653589793238462643383279",
    ])
    func numbersOutsideTheExactRangeStayClose(text: String) throws {
        let expected = try #require(Double(text))
        let value = try #require(decodedDouble(text))
        #expect(abs(value - expected) <= expected * 1e-13)
    }

    @Test("an object field decodes to the nearest Double")
    func objectFieldDecodesToTheNearestDouble() throws {
        let json: StaticString = "{\"value\":1.14}"
        let object = try BoundedDynamicObject<64, 4>(decoding: ByteSlice(
            bytes: json.utf8Start,
            length: json.utf8CodeUnitCount
        ))
        var decoded: Double?
        object.withFields { fields in
            _ = fields.withValue(for: "value") { decoded = try? Double.decode(from: $0) }
        }
        #expect(decoded == 1.14)
    }
}

private func decodedDouble(_ text: String) -> Double? {
    let bytes = Array(text.utf8)
    return bytes.withUnsafeBufferPointer { buffer in
        JSONNumberView(lexeme: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)).doubleValue
    }
}

/// The texts that do not decode to the same bits as `Double(String)`.
private func misread(_ texts: [String]) -> [String] {
    texts.filter { decodedDouble($0)?.bitPattern != Double($0)?.bitPattern }
}

private func decimalText(_ value: Int, scale: Int, digits: Int) -> String {
    let fraction = String(value % scale)
    return "\(value / scale)." + String(repeating: "0", count: digits - fraction.count) + fraction
}

/// A small seeded generator, so that a failure can be repeated.
private struct SplitMix64 {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var mixed = state
        mixed = (mixed ^ (mixed >> 30)) &* 0xBF58_476D_1CE4_E5B9
        mixed = (mixed ^ (mixed >> 27)) &* 0x94D0_49BB_1331_11EB
        return mixed ^ (mixed >> 31)
    }
}
