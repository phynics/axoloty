// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
import AxolotyWire
@testable import AxolotyObjectModel

extension ObjectPredicateTests {
@Test func exactDecimalsAndNegativeZeroCompareWithoutDouble() throws {
    let equality = try ObjectPredicate<64, 4, 4, 256>(decoding: predicateSlice("{\"conditions\":[\"value\",[7,1.0]]}"))
    let zero = try ObjectPredicate<64, 4, 4, 256>(decoding: predicateSlice("{\"conditions\":[\"value\",[7,-0.0]]}"))
    let object = try predicateObject("{\"value\":1e0}")
    let equalityMatched = equality.matches(object: object)
    let zeroMatched = zero.matches(object: object)
    #expect(equalityMatched)
    #expect(zeroMatched == false)
}

@Test func arbitraryExponentOrderingRemainsExact() throws {
    let equal = try ObjectPredicate<64, 4, 4, 256>(decoding: predicateSlice("{\"conditions\":[\"v\",[7,1e1000000]]}"))
    let different = try ObjectPredicate<64, 4, 4, 256>(decoding: predicateSlice("{\"conditions\":[\"v\",[7,1e1000001]]}"))
    let greater = try ObjectPredicate<64, 4, 4, 256>(decoding: predicateSlice("{\"conditions\":[\"v\",[2,1e1000000]]}"))
    let negative = try ObjectPredicate<64, 4, 4, 256>(decoding: predicateSlice("{\"conditions\":[\"v\",[2,-1e-1000000]]}"))
    let object = try predicateObject("{\"v\":1e1000000}")
    let largerObject = try predicateObject("{\"v\":1e1000001}")
    let negativeObject = try predicateObject("{\"v\":-1e-1000001}")
    let equalMatched = equal.matches(object: object)
    let differentMatched = different.matches(object: object)
    let greaterMatched = greater.matches(object: largerObject)
    let negativeMatched = negative.matches(object: negativeObject)
    #expect(equalMatched)
    #expect(!differentMatched)
    #expect(greaterMatched)
    #expect(negativeMatched)
}

/// Each pair is in strictly ascending order.
@Test(arguments: [
    ("0", "0.05"), ("0", "0.0001"), ("-0", "1e-9"), ("0e5", "1e-9"), ("-0.05", "0"), ("-1", "-0.05"),
    ("0.05", "0.5"), ("0.09", "0.1"), ("99.9", "100"), ("-100", "-99.9"),
    ("123456789012e-21", "0.123456789012"), ("123456789012e-12", "123456789012e-11"),
    ("1e17", "1e99999999999999999"), ("1e-100000000000000000", "1e-99999999999999999"),
    ("-1e100000000000000000", "-1e99999999999999999")
])
func decimalOrderingIsExact(smaller: String, larger: String) {
    #expect(compareDecimals(smaller, larger) == -1)
    #expect(compareDecimals(larger, smaller) == 1)
}

@Test(arguments: [
    ("0", "-0.0"), ("0e5", "0.00"), ("12e-21", "0.12e-19"), ("100", "1E+2"), ("1.50", "15e-1"),
    ("0.001e003", "1"), ("-2.5e1", "-25")
])
func equalDecimalsCompareEqualInEverySpelling(first: String, second: String) {
    #expect(compareDecimals(first, second) == 0)
    #expect(compareDecimals(second, first) == 0)
}

/// Exponents and significands have no length limit of their own. A peer
/// chooses both, so a long one must neither trap nor take quadratic time.
@Test func longNumbersCompareExactly() {
    let nines = String(repeating: "9", count: 600)
    #expect(compareDecimals("1e\(nines)", "1e1\(nines)") == -1)
    #expect(compareDecimals("1e-\(nines)", "1e\(nines)") == -1)
    #expect(compareDecimals("1e000\(nines)", "1e\(nines)") == 0)
    #expect(compareDecimals("10e\(nines.dropLast())8", "1e\(nines)") == 0)
    let ones = String(repeating: "1", count: 200_000)
    #expect(compareDecimals(ones + "1", ones + "2") == -1)
}

@Test func thresholdAtZeroMatchesSmallFractions() throws {
    let positive = try ObjectPredicate<64, 4, 4, 256>(path: "v", expression: .greaterThan(.number("0")))
    let object = try predicateObject("{\"v\":0.05}")
    let matched = positive.matches(object: object)
    #expect(matched)
}

@Test func stringOrderingUsesScalarLexicographicOrder() throws {
    let greater = try ObjectPredicate<64, 4, 4, 128>(path: "name", expression: .greaterThan(.string("aa")))
    let object = try predicateObject("{\"name\":\"b\"}")
    let matched = greater.matches(object: object)
    #expect(matched)
}

@Test func wireStringsDoNotTruncateAndOversizeIsRejected() throws {
    let predicate = try ObjectPredicate<8, 4, 2, 1024>(path: "name", expression: .equals(.string("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa")))
    let object = try BoundedDynamicObject<1024, 8>(decoding: predicateSlice("{\"name\":\"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}"))
    let matched = predicate.matches(object: object)
    #expect(matched)

    let oversized = "{\"name\":\"\(String(repeating: "a", count: WireBufferConfig.maxPayloadSize))\"}"
    #expect(throws: ObjectError.self) {
        let bytes = Array(oversized.utf8)
        try bytes.withUnsafeBufferPointer { buffer in
            _ = try BoundedDynamicObject<1024, 8>(decoding: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
        }
    }
}
}

private func compareDecimals(_ lhs: String, _ rhs: String) -> Int {
    Array(lhs.utf8).withUnsafeBufferPointer { left in
        Array(rhs.utf8).withUnsafeBufferPointer { right in
            PredicateDecimalComparison.compare(
                ByteSlice(bytes: left.baseAddress!, length: left.count),
                ByteSlice(bytes: right.baseAddress!, length: right.count)
            )
        }
    }
}
