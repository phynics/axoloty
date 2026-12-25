// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
import AxolotyTestSupport
import AxolotyWire
import Foundation
import Testing

private let requesterID = "00000000-0000-4000-8000-00000000000a"
private let responderID = "00000000-0000-4000-8000-00000000000b"
private let probeID = "ab000000-0000-4000-8000-0000000000c1"
private let probeType = "com.example.Probe"

private struct Probe: Codable, Sendable, Equatable {
    struct Calibration: Codable, Sendable, Equatable {
        var offset: Double
        var note: String?
    }

    var coreType = "CoatyObject"
    var objectType = probeType
    var objectId: UUID16
    var name = "a \"b\" \\ / \n °🌡"
    var celsius = 1.14
    var location: String?
    var calibration = Calibration(offset: -0.5)
    var samples = [0.1, 0.30000000000000004]
}

private struct Sample: Codable, Sendable {
    var celsius: Double
}

private struct Dated: Codable, Sendable {
    var at: Date
}

private func probe() throws -> Probe {
    Probe(objectId: try #require(UUID16(parsing: probeID)))
}

private func soon() -> ContinuousClock.Instant {
    ContinuousClock.now.advanced(by: .seconds(20))
}

private func wire(_ profile: WireProfile) -> WireCodec {
    WireCodec(profile: profile, maximumPayloadBytes: WireBufferConfig.maxPayloadSize)
}

private func encoded<Value: Codable & Sendable>(
    _ value: Value, _ profile: WireProfile = .coaty3JSON
) throws -> [UInt8] {
    try RuntimeContractWire.encodeValue(value, using: .json(), wire: wire(profile))
}

private func decoded<Value: Codable & Sendable>(_ bytes: [UInt8], as type: Value.Type) throws -> Value {
    try bytes.withUnsafeBufferPointer { buffer in
        try RuntimeValueCodec<Value>.json().decodeValue(
            ByteSlice(bytes: buffer.baseAddress!, length: buffer.count), wire(.coaty3JSON)
        )
    }
}

/// Why `value` cannot be encoded, or `nil` when it can.
private func refusal<Value: Codable & Sendable>(_ value: Value, _ profile: WireProfile = .coaty3JSON) -> String? {
    do {
        _ = try encoded(value, profile)
        return nil
    } catch {
        return String(describing: error)
    }
}

private struct JSONNode: Sendable {
    let transport: TestTransport
    let runtime: AxolotyRuntime

    init(
        _ source: String, profile: WireProfile = .coaty3JSON, capacities: RuntimeCapacities? = nil,
        configure: (inout RuntimeBuilder) throws -> Void = { _ in }
    ) async throws {
        var builder = try RuntimeBuilder(sourceID: try #require(UUID16(parsing: source)), namespace: "test", capacities: capacities ?? RuntimeCapacities())
        try configure(&builder)
        transport = TestTransport(wireProfile: profile)
        runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
    }

    func published(_ event: String, count: Int = 1) async throws -> [RuntimeOutboundMessage] {
        let transport = transport
        try await waitUntil("\(count) published \(event)") {
            await transport.publications().filter { routeEventType($0.route) == event }.count >= count
        }
        return await transport.publications().filter { routeEventType($0.route) == event }
    }

    /// Carries the `number`th published `event` to `other`.
    func forward(_ event: String, _ number: Int = 1, to other: JSONNode) async throws {
        let message = try await published(event, count: number)[number - 1]
        #expect(await other.runtime.receive(
            .profile(route: message.route, payload: message.payload, nowMS: monotonicNowMS())
        ) == .accepted)
    }
}

extension AxolotyRuntimeTests {
    // MARK: - JSON codec

    @Test("the JSON codec writes plain JSON and reads it back")
    func jsonCodecBytes() throws {
        let value = try probe()
        let bytes = try encoded(value)
        let expected = #"{"calibration":{"offset":-0.5},"celsius":1.14,"coreType":"CoatyObject","#
            + #""name":"a \"b\" \\ / \n °🌡","objectId":"\#(probeID)","objectType":"com.example.Probe","#
            + #""samples":[0.1,0.30000000000000004]}"#
        #expect(String(decoding: bytes, as: UTF8.self) == expected)
        #expect(try decoded(bytes, as: Probe.self) == value)

        var full = value
        full.location = "roof"
        full.calibration.note = "€"
        #expect(try decoded(encoded(full), as: Probe.self) == full)
    }

    @Test("a JSON number keeps the exact Double", arguments: [
        1.14, 1.36, 0.1, -0.0, 21, 1e-7, 1e100, 1e-300, Double.greatestFiniteMagnitude,
    ])
    func jsonCodecDouble(value: Double) throws {
        #expect(try decoded(encoded(value), as: Double.self).bitPattern == value.bitPattern)
        #expect(try decoded(encoded(Sample(celsius: value)), as: Sample.self).celsius.bitPattern
            == value.bitPattern)
    }

    @Test("the JSON codec accepts single values and arrays")
    func jsonCodecFragments() throws {
        #expect(try encoded(42) == Array("42".utf8))
        #expect(try encoded("a\n") == Array(#""a\n""#.utf8))
        #expect(try encoded(true) == Array("true".utf8))
        #expect(try encoded([1, 2]) == Array("[1,2]".utf8))
        #expect(try decoded(Array("42".utf8), as: Int.self) == 42)
        #expect(try decoded(Array(#""a\n""#.utf8), as: String.self) == "a\n")
        #expect(try decoded(Array("true".utf8), as: Bool.self))
        #expect(try decoded(Array("[1,2]".utf8), as: [Int].self) == [1, 2])
    }

    @Test("the JSON codec refuses numbers and dates without a JSON form")
    func jsonCodecRefusals() throws {
        for number in [Double.nan, .infinity, -.infinity] {
            #expect(refusal(Sample(celsius: number))?.contains("celsius") == true)
        }
        #expect(refusal(Dated(at: Date()))?.contains("date format") == true)
        let result = RuntimeContractWire.returnResult(
            Array(#"{"result":{"at":0}}"#.utf8), using: RuntimeValueCodec<Dated>.json(), wire: wire(.coaty3JSON)
        )
        guard case .failure(.undecodable(let reason)) = result else {
            Issue.record("a date was decoded")
            return
        }
        #expect(reason.contains("date format"))
    }

    @Test("the contract limits apply to the JSON codec")
    func jsonCodecLimits() throws {
        let wide = WireCodec(profile: .coaty3JSON, maximumPayloadBytes: 128 * 1_024)
        func fields(_ count: Int) -> [String: Int] {
            Dictionary(uniqueKeysWithValues: (0..<count).map { ("k\($0)", $0) })
        }
        for count in [24, 25, 255, 256] {
            let bytes = try RuntimeContractWire.encodeValue(fields(count), using: .json(), wire: wide)
            #expect(try decoded(bytes, as: [String: Int].self) == fields(count))
        }
        for count in [257, 5_000] {
            do throws(RuntimeContractError) {
                _ = try RuntimeContractWire.encodeValue(fields(count), using: .json(), wire: wide)
                Issue.record("\(count) fields were encoded")
            } catch {
                #expect(String(describing: error).contains("at most 256 top-level fields"))
            }
            let result = RuntimeContractWire.returnResult(
                Array(#"{"result":"#.utf8) + (try JSONEncoder().encode(fields(count))) + Array("}".utf8),
                using: RuntimeValueCodec<[String: Int]>.json(), wire: wide
            )
            guard case .failure(.undecodable(let reason)) = result else {
                Issue.record("\(count) fields were decoded")
                continue
            }
            #expect(reason.contains("at most 256 top-level fields"))
        }
        // Two quotes complete the text.
        let largest = WireBufferConfig.maxPayloadSize - 2
        #expect(refusal(String(repeating: "x", count: largest)) == nil)
        #expect(refusal(String(repeating: "x", count: largest + 1)) != nil)
    }

    @Test("256 fields fit in a value of 8 MiB")
    func jsonCodecLargeValue() throws {
        let hosted = WireCodec(profile: .coaty3JSON, maximumPayloadBytes: 8 * 1_024 * 1_024)
        var fields = Dictionary(uniqueKeysWithValues: (0..<255).map { ("k\($0)", "") })
        fields["large"] = String(repeating: "x", count: 8 * 1_024 * 1_024 - 4_096)
        let bytes = try RuntimeContractWire.encodeValue(fields, using: .json(), wire: hosted)
        let value = try bytes.withUnsafeBufferPointer { buffer in
            try RuntimeValueCodec<[String: String]>.json().decodeValue(
                ByteSlice(bytes: buffer.baseAddress!, length: buffer.count), hosted
            )
        }
        #expect(value == fields)
    }

    @Test("an object with up to 256 fields is observed, with 257 it is refused", arguments: [25, 255, 256, 257])
    func jsonCodecWideObject(count: Int) async throws {
        typealias Fields = [String: String]
        let contract = try RuntimeObjectContract<Fields>(objectType: probeType, object: .json())
        var object = ["objectId": probeID, "coreType": "CoatyObject", "objectType": probeType, "name": "wide"]
        for index in 4..<count { object["k\(index)"] = "" }
        let sent = object
        let large = try RuntimeCapacities(hosted: RuntimeHostedLimits(maximumPayloadBytes: 16_384), base: RuntimeCapacities())
        let sender = try await JSONNode(responderID, capacities: large)
        let reader = try await JSONNode(requesterID, capacities: large)

        if count > 256 {
            await #expect(throws: RuntimePublicationError.self) {
                try await sender.runtime.publish(contract.advertisement(sent))
            }
            #expect(await sender.transport.sentCount() == 0)
        }
        let payload = Array(#"{"object":"#.utf8) + (try JSONEncoder().encode(sent)) + Array("}".utf8)
        try await reader.runtime.observe(contract, overflow: .lossy(capacity: 4)) { events in
            if count > 256 {
                try #require(await reader.runtime.receive(.profile(
                    route: "coaty/3/test/ADV:CoatyObject/\(responderID)", payload: payload, nowMS: monotonicNowMS()
                )) == .accepted)
            } else {
                try await sender.runtime.publish(contract.advertisement(sent))
                try await sender.forward("ADV", to: reader)
            }
            var iterator = events.makeAsyncIterator()
            switch try #require(await iterator.next()).result {
            case .success(let received): #expect(count <= 256 && received == sent)
            case .failure(.undecodable(let reason)): #expect(count > 256 && reason.contains("at most 256"))
            case .failure(let failure): Issue.record("unexpected \(failure)")
            }
        }
        await sender.runtime.close()
        await reader.runtime.close()
    }

    @Test("a JSON object without the Coaty fields is not published")
    func jsonCodecRequiredFields() async throws {
        let node = try await JSONNode(requesterID)
        let contract = try RuntimeObjectContract<[String: String]>(objectType: probeType, object: .json())
        let complete = ["objectId": probeID, "coreType": "CoatyObject", "objectType": probeType, "name": ""]
        for missing in complete.keys.sorted() {
            var object = complete
            object[missing] = nil
            do throws(RuntimePublicationError) {
                try await node.runtime.publish(contract.advertisement(object))
                Issue.record("published without \(missing)")
            } catch {
                guard case .notEncodable(let reason) = error else {
                    Issue.record("unexpected \(error)")
                    continue
                }
                #expect(reason.contains(missing))
            }
        }
        #expect(await node.transport.sentCount() == 0)
        await node.runtime.close()
    }

    @Test("the JSON codec refuses axoloty/1 and nothing is sent")
    func jsonCodecProfile() async throws {
        let node = try await JSONNode(requesterID, profile: .axoloty1CBOR)
        let probes = try RuntimeObjectContract<Probe>(objectType: probeType, object: .json())
        let value = try probe()
        do throws(RuntimePublicationError) {
            try await node.runtime.publish(probes.advertisement(value))
            Issue.record("expected a failure")
        } catch {
            guard case .notEncodable(let reason) = error else {
                Issue.record("unexpected \(error)")
                return
            }
            #expect(reason.contains("axoloty/1"))
            #expect(reason.contains("RuntimeValueCodec.object"))
        }
        await #expect(throws: RuntimeRequestError.self) {
            _ = try await node.runtime.first(probes.update(value), deadline: soon())
        }
        #expect(await node.transport.sentCount() == 0)
        await node.runtime.close()

        // A CBOR map with one integer, {"result": 1}.
        let payload: [UInt8] = [0xA1, 0x66] + Array("result".utf8) + [0x01]
        let result = RuntimeContractWire.returnResult(
            payload, using: RuntimeValueCodec<Int>.json(), wire: wire(.axoloty1CBOR)
        )
        guard case .failure(.undecodable(let reason)) = result else {
            Issue.record("a CBOR value was decoded")
            return
        }
        #expect(reason.contains("axoloty/1"))
    }

    @Test("Codable values survive Advertise, Discover and Call")
    func jsonCodecEndToEnd() async throws {
        let value = try probe()
        let probes = try RuntimeObjectContract<Probe>(objectType: probeType, object: .json())
        let echo = try RuntimeCallContract<Probe, Probe>(operation: "probe.echo", parameters: .json(), output: .json())
        let last = try RuntimeCallContract<[Double], Double>(
            operation: "probe.last", parameters: .json(), output: .json()
        )
        let resolve = try Array(#"{"object":"#.utf8) + encoded(value) + Array("}".utf8)
        let provider = try await JSONNode(responderID) { builder in
            try builder.respond(to: .discover) { _ in .response(resolve) }
            try builder.respond(to: echo) { call in .response(call.parameters) }
            try builder.respond(to: last) { call in .response(call.parameters.last ?? 0) }
        }
        let reader = try await JSONNode(requesterID)
        let runtime = reader.runtime

        try await provider.runtime.publish(probes.advertisement(value))
        try await runtime.observe(probes, overflow: .lossy(capacity: 4)) { events in
            try await provider.forward("ADV", to: reader)
            var iterator = events.makeAsyncIterator()
            let observed = try #require(await iterator.next()).get()
            #expect(observed == value)
        }

        let discovered = Task { try await runtime.first(probes.discovery(), deadline: soon()).value }
        try await reader.forward("DSC", to: provider)
        try await provider.forward("RSV", to: reader)
        #expect(try await discovered.value == value)

        let echoed = Task { try await runtime.first(echo.request(value), deadline: soon()).value }
        try await reader.forward("CLL", to: provider)
        try await provider.forward("RTN", to: reader)
        #expect(try await echoed.value == value)

        let number = Task { try await runtime.first(last.request([0, 1.14]), deadline: soon()).value }
        try await reader.forward("CLL", 2, to: provider)
        try await provider.forward("RTN", 2, to: reader)
        #expect(try await number.value == 1.14)

        await reader.runtime.close()
        await provider.runtime.close()
    }

    // MARK: - UUID16

    @Test("UUID16 is lowercase text in Codable form and converts to and from UUID")
    func uuidCodable() throws {
        let value = try #require(UUID16(parsing: "ABCDEF01-2345-4789-8ABC-DEF012345678"))
        let lowercase = #"["abcdef01-2345-4789-8abc-def012345678"]"#
        #expect(try JSONEncoder().encode([value]) == Data(lowercase.utf8))
        for text in [lowercase, lowercase.uppercased()] {
            #expect(try JSONDecoder().decode([UUID16].self, from: Data(text.utf8)) == [value])
        }
        for malformed in [#"["abcdef01"]"#, #"["abcdef01234547898abcdef012345678----"]"#, "[1]", "[null]"] {
            #expect(throws: DecodingError.self) {
                _ = try JSONDecoder().decode([UUID16].self, from: Data(malformed.utf8))
            }
        }
        let foundation = try #require(UUID(uuidString: "ABCDEF01-2345-4789-8ABC-DEF012345678"))
        #expect(UUID16(foundation) == value)
        #expect(UUID(value) == foundation)
    }
}
