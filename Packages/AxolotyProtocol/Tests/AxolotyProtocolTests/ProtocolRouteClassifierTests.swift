// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
import AxolotyProtocol
import AxolotyWire

extension ProtocolProcessorTests {
    @Test("exact route classifier returns unrelated for empty routes regardless of configured literal")
    func exactRouteClassifierEmptyRoutes() {
        let nonEmptyClassifier = ExactProtocolRouteClassifier(externalRoute: "external/route")
        let emptyLiteralClassifier = ExactProtocolRouteClassifier(externalRoute: "")
        let emptySlice = protocolSlice("")

        #expect(nonEmptyClassifier.classify(emptySlice) == .unrelated)
        #expect(emptyLiteralClassifier.classify(emptySlice) == .unrelated)
    }

    @Test("exact route classifier returns unrelated for routes exceeding maxRouteBytes")
    func exactRouteClassifierOversizedRoutes() {
        let classifier = ExactProtocolRouteClassifier(externalRoute: "external/route")
        let overLongLiteralClassifier = ExactProtocolRouteClassifier(
            externalRoute: "external/overlong-literal-0123456789abcdefghijklmnopqrstuvwxyz-0123456789abcdefghijklmnopqrstuvwxyz-0123456789abcdefghijklmnopqrstuvwxyz-0123456789abcdefghijklmnopqrstuvwxyz-0123456789abcdefghijklmnopqrstuvwxyz-0123456789abcdefghijklmnopqrstuvwxyz-0123456789abcdefghijklmnopqrstuvwxyz"
        )
        let overLongRoute = Array(repeating: UInt8(ascii: "a"), count: ProtocolBufferConfig.maxRouteBytes + 1)
        let matchingOverLongLiteral = Array(
            "external/overlong-literal-0123456789abcdefghijklmnopqrstuvwxyz-0123456789abcdefghijklmnopqrstuvwxyz-0123456789abcdefghijklmnopqrstuvwxyz-0123456789abcdefghijklmnopqrstuvwxyz-0123456789abcdefghijklmnopqrstuvwxyz-0123456789abcdefghijklmnopqrstuvwxyz-0123456789abcdefghijklmnopqrstuvwxyz".utf8
        )
        #expect(matchingOverLongLiteral.count > ProtocolBufferConfig.maxRouteBytes)

        overLongRoute.withUnsafeBufferPointer { buffer in
            let slice = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            #expect(classifier.classify(slice) == .unrelated)
            #expect(overLongLiteralClassifier.classify(slice) == .unrelated)
        }
        matchingOverLongLiteral.withUnsafeBufferPointer { buffer in
            let slice = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            #expect(overLongLiteralClassifier.classify(slice) == .unrelated)
        }
    }

    @Test("exact route classifier distinguishes external matches from coaty routes at boundary lengths")
    func exactRouteClassifierMatchesAndNonMatches() {
        let classifier = ExactProtocolRouteClassifier(externalRoute: "external/io-1")
        #expect(classifier.classify(protocolSlice("external/io-1")) == .external)
        #expect(classifier.classify(protocolSlice("external/io-2")) == .coaty)
        #expect(classifier.classify(protocolSlice("external/io-1/sub")) == .coaty)
        #expect(classifier.classify(protocolSlice("external/io")) == .coaty)

        let emptyLiteralClassifier = ExactProtocolRouteClassifier(externalRoute: "")
        #expect(emptyLiteralClassifier.classify(protocolSlice("coaty/route")) == .coaty)

        let maxRoute: StaticString = "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
        #expect(maxRoute.utf8CodeUnitCount == ProtocolBufferConfig.maxRouteBytes)
        let maxClassifier = ExactProtocolRouteClassifier(externalRoute: maxRoute)
        #expect(maxClassifier.classify(protocolSlice(maxRoute)) == .external)

        var differingAtLastByte = Array(repeating: UInt8(ascii: "a"), count: ProtocolBufferConfig.maxRouteBytes)
        differingAtLastByte[ProtocolBufferConfig.maxRouteBytes - 1] = UInt8(ascii: "b")
        differingAtLastByte.withUnsafeBufferPointer { buffer in
            let slice = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            #expect(maxClassifier.classify(slice) == .coaty)
        }
    }
}
