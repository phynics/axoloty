// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
import AxolotyTestSupport
import AxolotyWire
import Foundation
import Testing

private func hex(_ bytes: [UInt8]) -> String {
    bytes.map { ($0 < 16 ? "0" : "") + String($0, radix: 16) }.joined()
}

private let first = "11111111-1111-4111-8111-111111111111"
private let firstTagged = "d82550" + "11111111111141118111111111111111"

/// The codec against hand-written CBOR. `WireGoldenCorpusTests` covers every
/// event family against the independently generated corpus.
@Suite("RuntimeWirePayloadTests envelope codec")
struct RuntimeEnvelopeCodecTests {
    private func cbor(_ json: String, as family: RuntimeEventFamily = .ioValue) throws -> String {
        hex(try RuntimeEnvelopeCodec(profile: .axoloty1CBOR).encode(Array(json.utf8), as: family))
    }

    @Test("numbers keep their exact integer value or become the nearest Double", arguments: [
        ("0", "00"), ("-1", "20"), ("24", "1818"), ("1.0", "01"), ("1e2", "1864"), ("-0.0", "00"),
        ("1152921504606846977", "1b1000000000000001"),
        ("18446744073709551615", "1bffffffffffffffff"),
        ("-9223372036854775808", "3b7fffffffffffffff"),
        ("0.5", "fa3f000000"), ("0.1", "fb3fb999999999999a"),
        ("18446744073709551616", "fa5f800000")
    ])
    func numbers(json: String, expected: String) throws {
        #expect(try cbor(json) == expected)
    }

    @Test("other values", arguments: [
        ("true", "f5"), ("false", "f4"), ("null", "f6"), ("[]", "80"), ("{}", "a0"), (#""""#, "60"),
        (#""a\n\u00fc\ud83d\ude00""#, "68610ac3bcf09f9880"),
        (#" [ 1 , "x" ] "#, "82016178"),
        // Shorter keys go first, then the lower bytes.
        (#"{"bb":1,"c":2,"aa":3}"#, "a3616302626161036262" + "6201")
    ])
    func values(json: String, expected: String) throws {
        #expect(try cbor(json) == expected)
    }

    @Test("only the identifier fields of the schema become UUIDs")
    func identifiers() throws {
        let text = "7824" + hex(Array(first.utf8))
        let object = #"{"objectId":"\#(first)"}"#
        let key = "686f626a6563744964"
        #expect(try cbor(#"{"object":\#(object)}"#, as: .advertise) == "a1666f626a656374a1" + key + firstTagged)
        #expect(try cbor(#"{"object":{"name":"\#(first)"}}"#, as: .advertise) == "a1666f626a656374a1646e616d65" + text)
        #expect(try cbor(object, as: .discover) == "a1" + key + text)
        #expect(try cbor(#"{"result":\#(object)}"#, as: .returnEvent) == "a166726573756c74a1" + key + text)
        #expect(try cbor(#"{"objects":[\#(object)]}"#, as: .retrieve) == "a1676f626a6563747381a1" + key + firstTagged)
        let codec = RuntimeEnvelopeCodec(profile: .axoloty1CBOR)
        #expect(hex(try codec.encodeObject(Array(object.utf8))) == "a1" + key + firstTagged)
        for family in [RuntimeEventFamily.associate, .deadvertise] {
            let json = family == .associate
                ? #"{"ioActorId":"\#(first)","ioSourceId":"\#(first)"}"# : #"{"objectIds":["\#(first)","\#(first)"]}"#
            #expect(try cbor(json, as: family).components(separatedBy: firstTagged).count == 3)
        }
    }

    @Test("the codec refuses what a peer could not read", arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func refusals(profile: WireProfile) {
        let codec = RuntimeEnvelopeCodec(profile: profile, maximumPayloadBytes: 64)
        let deep = String(repeating: "[", count: 33) + String(repeating: "]", count: 33)
        let long = #"{"parameters":["\#(String(repeating: "x", count: 64))"]}"#
        for json in ["", "{", "[]", "1", #"{"a":1,"a":2}"#, #"{"a":1} {}"#, #"{"a":1e999}"#, #"{"a":\#(deep)}"#, long,
                     #"{"object":{"objectId":"no-uuid"}}"#, #"{"object":{"name":"a","name":"b"}}"#,
                     #"{"object":{"tags":[{"a":1,"\u0061":2}]}}"#] {
            #expect(throws: AxolotyError.self, "\(json)") { try codec.encode(Array(json.utf8), as: .update) }
        }
        #expect(throws: AxolotyError.self) { try codec.encode([0x22, 0xFF, 0x22], as: .ioValue) }
        #expect(throws: AxolotyError.self) { try codec.encodeObject(Array("[]".utf8)) }
    }

    @Test("the payload limit counts the encoded bytes", arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func payloadLimit(profile: WireProfile) throws {
        let json = Array(#"{"parameters":["0123456789"]}"#.utf8)
        let size = try RuntimeEnvelopeCodec(profile: profile).encode(json, as: .call).count
        #expect(try RuntimeEnvelopeCodec(profile: profile, maximumPayloadBytes: size).encode(json, as: .call).count == size)
        #expect(throws: AxolotyError.self) {
            try RuntimeEnvelopeCodec(profile: profile, maximumPayloadBytes: size - 1).encode(json, as: .call)
        }
    }

    @Test("a runtime accepts an encoded object and envelope", arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func publishes(profile: WireProfile) async throws {
        let transport = TestTransport(wireProfile: profile)
        let runtime = AxolotyRuntime(definition: try makeDefinition(), transport: transport)
        try await runtime.start()
        let codec = RuntimeEnvelopeCodec(profile: profile)
        let object = #"{"objectId":"\#(first)","coreType":"CoatyObject","objectType":"com.example.A","name":"a"}"#
        let envelope = try codec.encode(Array(#"{"object":\#(object)}"#.utf8), as: .advertise)
        #expect(await runtime.publish(.advertise(envelope)) == .accepted)
        let id = try #require(UUID16(parsing: first))
        #expect(await runtime.replace(
            objectID: id, object: try codec.encodeObject(Array(object.utf8)), waitingAtMost: .seconds(20)
        ) == .accepted)
        // Two routes for each Advertise, and the withdrawal between them.
        try await waitUntil("both versions are sent") { await transport.publications().count == 5 }
        #expect(await transport.publications().map(\.payload).filter { $0 == envelope }.count == 4)
        await runtime.close()
    }
}
