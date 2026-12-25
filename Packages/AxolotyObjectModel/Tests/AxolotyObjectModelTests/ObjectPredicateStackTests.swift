// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire
import Foundation
import Testing
@testable import AxolotyObjectModel

extension ObjectPredicateTests {
    /// Deeply nested values fit on the stack of a secondary thread, which has
    /// 512 KB on Apple platforms. A peer chooses the nesting of a filter.
    @Test(arguments: [
        ("[", "1", "]"),
        (#"{"a":"#, "1", "}"),
        (#"[{"a":"#, #""x""#, "}]")
    ])
    func deeplyNestedValuesNeedLittleStack(open: String, middle: String, close: String) async {
        let depth = open.count > 5 ? 15 : 30
        let json = Array(
            (String(repeating: open, count: depth) + middle + String(repeating: close, count: depth)).utf8
        )
        let results: [Bool] = await withCheckedContinuation { continuation in
            let thread = Thread {
                continuation.resume(returning: json.withUnsafeBufferPointer { buffer in
                    let value = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
                    var isExceeded = false
                    let isEqual = ObjectPredicateMatcher.jsonEqual(value, value, &isExceeded)
                    let isContained = ObjectPredicateMatcher.jsonContains(value, value, &isExceeded)
                    return [isEqual, isContained, !isExceeded]
                })
            }
            thread.stackSize = 256 << 10
            thread.start()
        }
        #expect(results == [true, true, true])
    }

    /// Whitespace, escaped keys and separators in strings do not change a comparison.
    @Test(arguments: [
        (#"{ "a" : [ 1 , { "b:," : "}]" } ] , "c" : { } }"#, #"{"c":{},"\u0061":[1,{"b:,":"}]"}]}"#, true),
        (#"{"a":1,"b":2}"#, #"{"a":1}"#, false),
        (#"{"a":1}"#, #"{"a":1,"b":2}"#, false),
        (#"{"a":1,"b":2}"#, #"{"a":1,"c":2}"#, false),
        (#"{"a":"\\"}"#, #"{"a":"\u005c"}"#, true),
        (#"{"a":"\""}"#, #"{"a":"\u0022"}"#, true),
        ("{ }", "{}", true)
    ])
    func objectsCompareByTheirFields(left: String, right: String, expected: Bool) {
        for (first, second) in [(left, right), (right, left)] {
            var first = first
            var second = second
            var isExceeded = false
            let isEqual = first.withUTF8 { firstBytes in
                second.withUTF8 { secondBytes in
                    ObjectPredicateMatcher.jsonEqual(
                        ByteSlice(bytes: firstBytes.baseAddress!, length: firstBytes.count),
                        ByteSlice(bytes: secondBytes.baseAddress!, length: secondBytes.count),
                        &isExceeded
                    )
                }
            }
            #expect(isEqual == expected)
            #expect(!isExceeded)
        }
    }
}
