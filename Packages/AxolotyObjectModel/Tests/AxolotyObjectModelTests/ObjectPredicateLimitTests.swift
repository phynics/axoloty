// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
import AxolotyWire
@testable import AxolotyObjectModel

extension ObjectPredicateTests {
/// An empty property name is a valid path segment.
@Test(arguments: [
    (#"["","a"],[7,1]"#, true),
    (#"["","a"],[7,2]"#, false),
    (#"[""],[9]"#, true),
    (#"["",""],[9]"#, false)
])
func emptyPathSegmentsKeepTheirPlace(condition: String, expected: Bool) throws {
    let object = #"{"":{"a":1},"b":3}"#
    #expect(try matches(#"{"conditions":[\#(condition)]}"#, object) == expected)
    let grouped = #"{"conditions":{"and":[[\#(condition)],["b",[7,3]]]}}"#
    #expect(try matches(grouped, object) == expected)
    #expect(try reencoded(grouped) == grouped)
}

@Test func emptyPathSegmentsCountAgainstTheCapacity() {
    let bytes = Array(#"{"conditions":[["","",""],[9]]}"#.utf8)
    #expect(throws: ObjectError(.capacityExceeded)) {
        try bytes.withUnsafeBufferPointer { buffer in
            _ = try ObjectPredicate<4, 2, 2, 64>(decoding: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
        }
    }
}

/// A comparison that exceeds a scratch limit proves nothing. Neither the
/// operation nor its negation may match.
@Test func exceededLimitsMatchNeitherAnOperationNorItsNegation() throws {
    let longString = String(repeating: "a", count: 513)
    let longArray = (0..<513).map { _ in "1" }.joined(separator: ",")
    let wideObject = (0..<25).map { #""k\#($0)":1"# }.joined(separator: ",")
    let cases: [(value: String, path: String, positive: String, negative: String)] = [
        (#""\#(longString)""#, "v", #"[11,"a"]"#, #"[12,"a"]"#),
        ("[\(longArray)]", "v", "[11,1]", "[12,1]"),
        ("1", "v", "[13,[\(longArray)]]", "[14,[\(longArray)]]"),
        ("{\(wideObject)}", "v.k1", "[9]", "[10]"),
        ("{\(wideObject)}", "v", #"[11,{"k1":1}]"#, #"[12,{"k1":1}]"#)
    ]
    for item in cases {
        let object = #"{"v":\#(item.value)}"#
        #expect(try !matches(#"{"conditions":["\#(item.path)",\#(item.positive)]}"#, object))
        #expect(try !matches(#"{"conditions":["\#(item.path)",\#(item.negative)]}"#, object))
    }
}

/// Equality has no scratch limit, so a long string still differs from a short one.
@Test func longStringsCompareExactlyForEquality() throws {
    let longString = String(repeating: "a", count: 600)
    let object = #"{"v":"\#(longString)"}"#
    let cases: [(operand: String, isEqual: Bool)] = [
        (longString, true), (String(longString.dropLast()) + #"\u0061"#, true),
        ("foo", false), ("", false), (String(longString.dropLast()) + "b", false), (longString + "a", false)
    ]
    for item in cases {
        let operand = "\"\(item.operand)\""
        #expect(try matches(#"{"conditions":["v",[7,\#(operand)]]}"#, object) == item.isEqual)
        #expect(try matches(#"{"conditions":["v",[8,\#(operand)]]}"#, object) == !item.isEqual)
        #expect(try matches(#"{"conditions":["v",[13,[\#(operand)]]]}"#, object) == item.isEqual)
        #expect(try matches(#"{"conditions":["v",[14,[\#(operand)]]]}"#, object) == !item.isEqual)
    }
}

/// CoatyJS accepts the bounds in either order and compares strings too. A
/// value of another type is neither inside nor outside, because Axoloty does
/// not convert types as CoatyJS does.
@Test(arguments: [
    (#""m""#, #""a","z""#, true, false),
    (#""m""#, #""z","a""#, true, false),
    (#""zz""#, #""a","z""#, false, true),
    ("5", "9,1", true, false),
    ("10", "1,9", false, true),
    ("true", "1,9", false, false),
    (#""m""#, "1,9", false, false)
])
func betweenFollowsCoatyOrdering(value: String, bounds: String, inside: Bool, outside: Bool) throws {
    let object = #"{"v":\#(value)}"#
    #expect(try matches(#"{"conditions":["v",[4,\#(bounds)]]}"#, object) == inside)
    #expect(try matches(#"{"conditions":["v",[5,\#(bounds)]]}"#, object) == outside)
}

@Test(arguments: [
    ("%abc", "%c", true),
    ("100%", "%", true),
    ("a%b%c", "a%c", true),
    ("100%", #"100\\%"#, true),
    ("100x", #"100\\%"#, false),
    ("%abc", "%d", false)
])
func likeTreatsPercentInTheValueAsText(value: String, pattern: String, expected: Bool) throws {
    #expect(try matches(#"{"conditions":["v",[6,"\#(pattern)"]]}"#, #"{"v":"\#(value)"}"#) == expected)
}
}

private typealias LargePredicate = ObjectPredicate<8, 8, 4, 2048>

private func matches(_ filter: String, _ object: String) throws -> Bool {
    try withSlice(filter) { filterBytes in
        try withSlice(object) { objectBytes in
            let predicate = try LargePredicate(decoding: filterBytes)
            return predicate.matches(object: try BoundedDynamicObject<2048, 8>(decoding: objectBytes))
        }
    }
}

private func reencoded(_ filter: String) throws -> String {
    try withSlice(filter) { bytes in
        let predicate = try LargePredicate(decoding: bytes)
        var output = [UInt8](repeating: 0, count: 256)
        let length = try output.withUnsafeMutableBufferPointer { buffer -> Int in
            var writer = WireWriter(buffer: buffer.baseAddress!, capacity: buffer.count)
            try predicate.encode(to: &writer)
            return writer.position
        }
        return String(decoding: output[..<length], as: UTF8.self)
    }
}

private func withSlice<Result>(_ text: String, _ body: (ByteSlice) throws -> Result) throws -> Result {
    try Array(text.utf8).withUnsafeBufferPointer { buffer in
        try body(ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
    }
}
