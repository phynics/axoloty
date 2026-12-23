// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@_spi(AxolotyRuntimeAdapter) import AxolotyWire
import Testing
#if os(Linux)
import Glibc
#else
import Darwin
#endif

@Suite(.serialized)
struct ProtocolFrameCapacityTests {
    @Test
    func commonFrames() { exercise(limit: 2_048) }

    @Test
    func intermediateFrames() { exercise(limit: 8 * 1_024 * 1_024) }

    @Test
    func referenceFrames() { exercise(limit: 64 * 1_024 * 1_024) }

    private func exercise(limit: Int) {
        for profile in WireProfile.allCases {
            let codec = limit == 2_048 ? WireCodec(profile: profile)
                : WireCodec(profile: profile, maximumPayloadBytes: limit)
            let topic = profile == .coaty3JSON
                ? protocolSlice("coaty/3/test/ADV:CoatyObject/00000000-0000-4000-8000-000000000001")
                : protocolSlice("axoloty/1/test/ADV:CoatyObject/00000000-0000-4000-8000-000000000001")
            topic.withBytes { pointer, count in
                let route = TopicView(topicBytes: pointer.assumingMemoryBound(to: UInt8.self), length: count)
                withFrame(profile, size: limit) { base, blobEnd in
                    let payload = ByteSlice(bytes: base, length: limit)
                    checkCodec(codec, payload: payload, base: base)
                    process(codec, route: route, payload: payload, expected: .accepted)
                    base[blobEnd - 1] = 0xFF
                    process(codec, route: route, payload: payload, expected: .rejected(.malformedPayload))
                }
                withFrame(profile, size: limit + 1) { base, _ in
                    let payload = ByteSlice(bytes: base, length: limit + 1)
                    let larger = WireCodec(profile: profile, maximumPayloadBytes: limit + 1)
                    let valid = larger.reader(bytes: base, length: limit + 1)
                    #expect((try? AdvertiseWireData(from: valid)) != nil)
                    do throws(WireDecodeError) {
                        try codec.reader(bytes: base, length: limit + 1).validate()
                        Issue.record("Accepted an oversized frame")
                    } catch {
                        guard case .payloadExceedsLimit = error.reason else {
                            Issue.record(error)
                            return
                        }
                    }
                    process(codec, route: route, payload: payload, expected: .rejected(.capacityExceeded))
                }
            }
        }
    }

    // An unaligned envelope with a large text field followed by required
    // identity data. Allocate only the actual input and a one-byte prefix.
    private func withFrame(
        _ profile: WireProfile, size: Int, body: (UnsafeMutablePointer<UInt8>, Int) -> Void
    ) {
        let id = "00000000-0000-4000-8000-000000000002"
        var prefix: [UInt8]
        let suffix: [UInt8]
        if profile == .coaty3JSON {
            prefix = Array(#"{"object":{"blob":""#.utf8)
            suffix = Array(#"","coreType":"CoatyObject","objectId":"\#(id)"}}"#.utf8)
        } else {
            prefix = [0xA1, 0x66] + Array("object".utf8) + [0xA3, 0x64] + Array("blob".utf8)
            suffix = [0x68] + Array("coreType".utf8) + [0x6B] + Array("CoatyObject".utf8)
                + [0x68] + Array("objectId".utf8) + [0x78, 36] + Array(id.utf8)
            let head = size > 65_535 ? 5 : 3
            let count = size - prefix.count - suffix.count - head
            prefix.append(head == 5 ? 0x7A : 0x79)
            for index in (0..<(head - 1)).reversed() {
                prefix.append(UInt8(truncatingIfNeeded: count >> (8 * index)))
            }
        }
        var input = [UInt8](repeating: 0x61, count: size + 1)
        input.replaceSubrange(1...prefix.count, with: prefix)
        let end = size - suffix.count
        input.replaceSubrange((end + 1)...size, with: suffix)
        input.withUnsafeMutableBufferPointer { buffer in
            let base = buffer.baseAddress!.advanced(by: 1)
            #expect(Int(bitPattern: base) % 8 != 0)
            body(base, end)
        }
    }

    private func checkCodec(_ codec: WireCodec, payload: ByteSlice, base: UnsafePointer<UInt8>) {
        var scratch = InlineWireParserWorkspace<32>()
        let start = ContinuousClock.now
        let reader = codec.reader(bytes: base, length: payload.length, workspace: &scratch)
        let elapsed = start.duration(to: .now)
        print("frame \(codec.profile) bytes=\(payload.length) reader=\(MemoryLayout<WireReader>.stride) scan=\(elapsed)")
        do {
            let event = try BorrowedWireEvent(eventType: .advertise, from: reader)
            var buffer = [UInt8](repeating: 0xFF, count: payload.length + 1)
            try buffer.withUnsafeMutableBufferPointer { output throws(WireEncodeError) in
                let bounded = WireCodec(profile: codec.profile, maximumPayloadBytes: codec.maximumPayloadBytes)
                var writer = bounded.writer(buffer: output.baseAddress!, capacity: output.count)
                try event.encode(to: &writer)
                #expect(writer.position == payload.length)
                #expect(writer.remaining == 0)
                #expect(output[payload.length] == 0xFF)
                #expect(throws: WireEncodeError.bufferOverflow) { try writer.writeInt(0) }
            }
            // A Swift loop over 64 MiB is slow in a debug build.
            let unchanged = buffer.withUnsafeBytes { memcmp($0.baseAddress!, base, payload.length) == 0 }
            #expect(unchanged)
        } catch {
            Issue.record(error)
        }
    }

    private func process(
        _ codec: WireCodec, route: TopicView, payload: ByteSlice, expected: ProtocolProcessOutcome
    ) {
        guard let frame = try? BorrowedProtocolFrame(topic: route, payload: payload) else {
            Issue.record("Invalid test route")
            return
        }
        for inbound in [true, false] {
            var processor = ProtocolProcessor<2>(
                wireCodec: WireCodec(profile: codec.profile), maximumPayloadBytes: codec.maximumPayloadBytes
            )
            var sink = InlineProtocolActionSink<2>()
            let before = processor.state
            let start = ContinuousClock.now
            let result = inbound
                ? processor.processInbound(.profile(frame), nowMS: 1, sink: &sink)
                : processor.processOutbound(.advertise(sourceID: .zero, payload: payload), sink: &sink)
            let elapsed = start.duration(to: .now)
            #expect(result == expected)
            if expected == .accepted {
                print("advertise \(codec.profile) bytes=\(payload.length) inbound=\(inbound) elapsed=\(elapsed)")
                #expect(sink.count == 1)
                #expect(processor.state != before)
            } else {
                #expect(sink.count == 0)
                #expect(processor.state == before)
            }
        }
    }
}

extension ProtocolFrameCapacityTests {
    @Test
    func explicitCodecAndProcessorBoundsCompose() {
        let payload = protocolSlice(#"{"object":{}}"#)
        for (codecLimit, processorLimit) in [(5, 100), (100, 5)] {
            var processor = ProtocolProcessor<2>(
                wireCodec: WireCodec(profile: .coaty3JSON, maximumPayloadBytes: codecLimit),
                maximumPayloadBytes: processorLimit
            )
            let before = processor.state
            var sink = InlineProtocolActionSink<2>()
            let result = processor.processOutbound(
                .channel(sourceID: .zero, payload: payload, identifier: protocolSlice("test")), sink: &sink
            )
            #expect(result == .rejected(.capacityExceeded))
            #expect(processor.state == before)
            #expect(sink.count == 0)
        }
    }

    @Test
    func configuredFilterMatchesLargeOperands() {
        let text = String(repeating: "a", count: 3_000)
        let padding = String(repeating: " ", count: 2_100)
        let escaped = String(repeating: #"\u0061"#, count: 400)
        let tooMany = String(repeating: "0,", count: 512) + "0"
        let cases = [
            (#"7,"\#(text)""#, #""""#, false),
            (#"11,"\#(text)""#, #""a""#, false),
            (#"7,"\#(escaped)""#, #""\#(String(repeating: "a", count: 400))""#, true),
            ("7,[\(padding)\(tooMany)]", "[]", false),
            ("13,[1,\(padding)2]", "1", true),
            ("7,[1,\(padding)2]", "[1,2]", true),
            (#"7,{"a":\#(padding)1}"#, #"{"a":1}"#, true)
        ]
        for (expression, value, expected) in cases {
            let bytes = Array(#"{"conditions":["v",[\#(expression)]]}"#.utf8)
            let objectBytes = Array(#"{"v":\#(value)}"#.utf8)
            do {
                let matched = try bytes.withUnsafeBufferPointer { filter in
                    let adapter = try CoatyFilterAdapter<4, 4, 4, 4096>(
                        decoding: ByteSlice(bytes: filter.baseAddress!, length: filter.count),
                        maximumPayloadBytes: filter.count
                    )
                    return try objectBytes.withUnsafeBufferPointer { object in
                        let candidate = try BoundedDynamicObject<512, 4>(
                            decoding: ByteSlice(bytes: object.baseAddress!, length: object.count)
                        )
                        return adapter.matches(object: candidate)
                    }
                }
                #expect(matched == expected)
            } catch { Issue.record(error) }
        }
    }

    @Test
    func filterStorageRemainsSeparateFromFrameAdmission() {
        let text = String(repeating: "a", count: 3_000)
        let bytes = Array(#"{"conditions":["v",[7,"\#(text)"]]}"#.utf8)
        bytes.withUnsafeBufferPointer { input in
            let filter = ByteSlice(bytes: input.baseAddress!, length: input.count)
            typealias Large = CoatyFilterAdapter<4, 4, 4, 4096>
            typealias Small = CoatyFilterAdapter<4, 4, 4, 128>
            do throws(ProtocolError) {
                _ = try Large(decoding: filter, maximumPayloadBytes: input.count)
            } catch { Issue.record(error) }
            do throws(ProtocolError) {
                _ = try Large(decoding: filter)
                Issue.record("Legacy adapter accepted oversized input")
            } catch {
                #expect(error.code == .malformedPayload)
                #expect(error.detail == UInt16(ObjectError.Reason.invalidPredicate.rawValue))
            }
            do throws(ProtocolError) {
                _ = try Large(decoding: filter, maximumPayloadBytes: input.count - 1)
                Issue.record("Configured adapter accepted oversized input")
            } catch { #expect(error.code == .capacityExceeded) }
            do throws(ProtocolError) {
                _ = try Small(decoding: filter, maximumPayloadBytes: input.count)
                Issue.record("Small adapter exceeded predicate storage")
            } catch { #expect(error.code == .capacityExceeded) }
        }
    }
}

extension ProtocolFrameCapacityTests {
    @Test
    func processorAcceptsConfiguredChannelFrame() {
        let payload = #"{"object":{"text":""# + String(repeating: "a", count: 4_096) + #""}}"#
        do {
            try withBorrowedFrame(
                topic: "coaty/3/test/CHN:fixture/00000000-0000-0000-0000-000000000000",
                payload: payload
            ) { frame in
                var processor = ProtocolProcessor<2>(maximumPayloadBytes: payload.utf8.count)
                var sink = InlineProtocolActionSink<2>()
                let outcome = processor.processInbound(.profile(frame), nowMS: 1, sink: &sink)
                #expect(outcome == .accepted)
                #expect(sink.count == 1)
            }
        } catch {
            Issue.record(error)
        }
    }
}
