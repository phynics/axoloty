// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
import AxolotyWire
@testable import AxolotyObjectModel

extension ObjectPredicateTests {
/// `contains` and `notContains` give the results of the CoatyJS `ObjectMatcher`.
@Test(arguments: coatyContainment)
func containmentFollowsCoaty(value: String, operand: String, expected: Bool) throws {
    let result = try containment(of: operand, in: value)
    #expect(result.contains == expected)
    #expect(result.notContains == !expected)
}

/// CoatyJS throws an error for these pairs. Axoloty finds no match.
@Test(arguments: [
    (#"{"a":1}"#, "null"),
    (#"[{"a":1}]"#, "[null]"),
    (#"{"a":{"b":1}}"#, #"{"a":null}"#)
])
func anObjectDoesNotContainNull(value: String, operand: String) throws {
    let result = try containment(of: operand, in: value)
    #expect(!result.contains)
    #expect(result.notContains)
}

/// Containment compares strings for equality, which has no scratch limit.
@Test func longStringsCompareExactlyForContainment() throws {
    let longString = String(repeating: "a", count: 600)
    let cases: [(operand: String, expected: Bool)] = [
        ("\"a\"", false), ("\"\(longString)\"", true), ("\"\(longString)a\"", false)
    ]
    for item in cases {
        for (value, operand) in [("\"\(longString)\"", item.operand), ("[\"\(longString)\"]", "[\(item.operand)]")] {
            let result = try containment(of: operand, in: value)
            #expect(result.contains == item.expected)
            #expect(result.notContains == !item.expected)
        }
    }
}

/// An array or object that is too large to read proves nothing, on any level.
@Test func nestedValuesAboveALimitMatchNeitherContainmentOperator() throws {
    let longArray = "[" + (0..<513).map { _ in "1" }.joined(separator: ",") + "]"
    let wideObject = "{" + (0..<25).map { #""k\#($0)":1"# }.joined(separator: ",") + "}"
    let cases: [(value: String, operand: String)] = [
        ("[\(longArray)]", "[[1]]"),
        ("[1]", longArray),
        ("[[1]]", "[\(longArray)]"),
        ("[\(wideObject)]", #"[{"k1":1}]"#),
        (#"{"a":\#(wideObject)}"#, #"{"a":{"k1":1}}"#),
        (#"{"k1":1}"#, wideObject)
    ]
    for item in cases {
        let result = try containment(of: item.operand, in: item.value)
        #expect(!result.contains)
        #expect(!result.notContains)
    }
}

/// A match in one element does not depend on another element that is too large.
@Test func anElementAboveALimitDoesNotHideAMatch() throws {
    let wideObject = "{" + (0..<25).map { #""k\#($0)":1"# }.joined(separator: ",") + "}"
    for value in [#"[{"k1":1,"b":2},\#(wideObject)]"#, #"[\#(wideObject),{"k1":1,"b":2}]"#] {
        let result = try containment(of: #"[{"k1":1}]"#, in: value)
        #expect(result.contains)
        #expect(!result.notContains)
    }
}

/// Nested arrays multiply the work, so a peer could ask for too much of it.
/// Work above the limit proves nothing, although CoatyJS finds a match here.
@Test(arguments: [(20, 100, true), (400, 400, false)])
func nestedContainmentHasAWorkLimit(operandCount: Int, valueCount: Int, isDecided: Bool) throws {
    let operand = "[" + (0..<operandCount).map { _ in "[2]" }.joined(separator: ",") + "]"
    let value = "[" + (0..<valueCount).map { _ in "[1]," }.joined() + "[2]]"
    let result = try containment(of: operand, in: value)
    #expect(result.contains == isDecided)
    #expect(!result.notContains)
}

/// Flat arrays that fill a frame of the default size stay below the work limit.
@Test func longFlatArraysAreAlwaysCompared() throws {
    let value = "[" + (100..<580).map { String($0) }.joined(separator: ",") + "]"
    let last = (0..<480).map { _ in "579" }.joined(separator: ",")
    let missing = (0..<479).map { _ in "579" }.joined(separator: ",") + ",580"
    let found = try containment(of: "[\(last)]", in: value)
    #expect(found.contains)
    #expect(!found.notContains)
    let absent = try containment(of: "[\(missing)]", in: value)
    #expect(!absent.contains)
    #expect(absent.notContains)
}
}

/// A value, an operand, and the result of `ObjectMatcher` in `@coaty/core` 2.4.0.
private let coatyContainment: [(String, String, Bool)] = [
    (#"[{"a":1,"b":2}]"#, #"[{"a":1}]"#, true),
    ("[[1,2,3]]", "[[1,2]]", true),
    (#""hello""#, #""ell""#, false),
    (#"[{"a":1}]"#, #"{"a":1}"#, false),
    (#""hello""#, #""hello""#, true),
    (#""hello""#, "\"\"", false),
    (#""é""#, #""\u00e9""#, true),
    ("\"\"", "\"\"", true),
    (#""1""#, "1", false),
    ("1", "1.0", true),
    ("12", "1", false),
    ("null", "null", true),
    ("null", "false", false),
    ("false", "null", false),
    ("true", "true", true),
    ("true", "false", false),
    ("[1,2,3]", "2", true),
    ("[1,2,3]", "4", false),
    (#"["a",null,true]"#, "null", true),
    (#"["a",null,true]"#, #""a""#, true),
    (#"["abc"]"#, #""b""#, false),
    (#"["abc"]"#, #"["b"]"#, false),
    ("[[1]]", "1", false),
    ("[[1]]", "[1]", false),
    ("[1]", "[[1]]", false),
    ("[1,2,3]", "[3,1]", true),
    ("[1,2]", "[1,1,1]", true),
    ("[1]", "[1,1]", true),
    ("[1]", "[1,4]", false),
    ("[]", "[]", true),
    ("[1]", "[]", true),
    ("[]", "[1]", false),
    ("[[]]", "[[]]", true),
    ("[[1]]", "[[]]", true),
    ("[1]", "[[]]", false),
    ("[{}]", "[{}]", true),
    (#"[{"a":1}]"#, "[{}]", true),
    ("[1]", "[{}]", false),
    ("[1]", "{}", false),
    ("[]", "{}", false),
    ("1", "[1]", false),
    ("1", "[]", false),
    (#""a""#, #"["a"]"#, false),
    ("null", "[]", false),
    ("null", "{}", false),
    ("{}", "{}", true),
    (#"{"a":1}"#, "{}", true),
    ("{}", #"{"a":1}"#, false),
    (#"{"a":1}"#, #"{"b":1}"#, false),
    (#"{"a":1}"#, #"{"a":2}"#, false),
    (#"{"a":null}"#, #"{"a":null}"#, true),
    (#"{"a":1}"#, #"{"a":null,"b":1}"#, false),
    (#"{"a":1}"#, #""a""#, false),
    (#"{"a":1}"#, "1", false),
    (#"{"a":[1,2]}"#, #"{"a":[2]}"#, true),
    (#"{"a":[1,2]}"#, #"{"a":2}"#, false),
    (#"{"a":"hello"}"#, #"{"a":"ell"}"#, false),
    (#"{"a":{"b":1,"c":2}}"#, #"{"a":{"b":1}}"#, true),
    (#"{"a":[{"b":[1,2],"c":3}]}"#, #"{"a":[{"b":[2]}]}"#, true),
    (#"{"a":[{"b":[1,2],"c":3}]}"#, #"{"a":[{"b":[3]}]}"#, false),
    ("[[[1,2],[3]],[4]]", "[[[2]]]", true),
    ("[[[1,2],[3]],[4]]", "[[[2],[3]],[4]]", true),
    ("[[[1,2],[3]],[4]]", "[[[2,3]]]", false),
    (#"[{"a":1},{"b":2}]"#, #"[{"a":1,"b":2}]"#, false),
    (#"[{"a":1,"b":2}]"#, #"[{"a":1},{"b":2}]"#, true),
    (#"[{"a":{"b":[{"c":1,"d":2}]}}]"#, #"[{"a":{"b":[{"d":2}]}}]"#, true),
    (#"{"a":1}"#, "[]", true),
    (#"{"0":1,"1":2}"#, "[1]", true),
    (#"{"0":1,"1":2}"#, "[1,2]", true),
    (#"{"0":1,"1":2}"#, "[2]", false),
    (#"{"00":1}"#, "[1]", false),
    (#"[{"0":1}]"#, "[[1]]", true)
]

private func containment(of operand: String, in value: String) throws -> (contains: Bool, notContains: Bool) {
    (try matches(operation: 11, operand, value), try matches(operation: 12, operand, value))
}

private func matches(operation: Int, _ operand: String, _ value: String) throws -> Bool {
    try withSlice(#"{"conditions":["v",[\#(operation),\#(operand)]]}"#) { filterBytes in
        try withSlice(#"{"v":\#(value)}"#) { objectBytes in
            let predicate = try ObjectPredicate<8, 8, 4, 2048>(decoding: filterBytes)
            return predicate.matches(object: try BoundedDynamicObject<2048, 8>(decoding: objectBytes))
        }
    }
}

private func withSlice<Result>(_ text: String, _ body: (ByteSlice) throws -> Result) throws -> Result {
    try Array(text.utf8).withUnsafeBufferPointer { buffer in
        try body(ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
    }
}
