// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyProtocol
import AxolotyWire
import Testing

extension ProtocolProcessorTests {
    @Test("An external Associate delivers the full rate and stores it only for a local endpoint",
          arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func associateRateWidth(profile: WireProfile) throws {
        let codec = WireCodec(profile: profile)
        let actor = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000000002"))
        let topic: StaticString = profile == .coaty3JSON
            ? "coaty/3/test/ASC:test-context/00000000-0000-4000-8000-000000000003"
            : "axoloty/1/test/ASC:test-context/00000000-0000-4000-8000-000000000003"
        let view = TopicView(topicBytes: topic.utf8Start, length: topic.utf8CodeUnitCount)
        let classifier = ExactProtocolRouteClassifier(externalRoute: "external/io-a")
        let object = try ratePayload(codec) { writer in
            try writer.beginObject()
            try writer.writeUUIDField("objectId", actor)
            try writer.writeComma()
            try writer.writeStringField("coreType", protocolSlice("IoActor"))
            try writer.writeComma()
            try writer.writeStringField("objectType", protocolSlice("coaty.IoActor"))
            try writer.endObject()
        }
        let advertisement = try OwnedAdvertiseWireData(profile: profile, object: object, privateData: nil)
        let ad = try ratePayload(codec) { try OwnedWireEvent.advertise(advertisement).encode(to: &$0) }

        for rate in [UInt32(0), 2_147_483_647, 2_147_483_648, UInt32.max] {
            let fields = try OwnedAssociateWireData(
                profile: profile, ioSourceId: Self.source, ioActorId: actor,
                associatingRoute: Array("external/io-a".utf8), isExternalRoute: nil, updateRateMS: rate
            )
            let payload = try ratePayload(codec) { try OwnedWireEvent.associate(fields).encode(to: &$0) }
            var processor = ProtocolProcessor<4>(wireCodec: codec)
            try payload.withUnsafeBufferPointer { bytes in
                let slice = ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
                let frame = try BorrowedProtocolFrame(topic: view, payload: slice)
                var foreign = InlineProtocolActionSink<2>()
                #expect(processor.processInbound(.profile(frame), nowMS: 1, classifier: classifier, sink: &foreign) == .accepted)
                #expect(processor.state.activeAssociations == 0)
                #expect(foreign.count == 1)
                guard case .deliver(let delivery) = foreign[0] else {
                    Issue.record("Expected foreign Associate delivery")
                    return
                }
                #expect(delivery.payload.ownedBytes() == payload)

                ad.withUnsafeBufferPointer { buffer in
                    var sink = InlineProtocolActionSink<2>()
                    let data = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
                    let operation = ProtocolLocalOperation.advertise(sourceID: Self.source, payload: data)
                    #expect(processor.processOutbound(operation, sink: &sink) == .accepted)
                }
                var local = InlineProtocolActionSink<2>()
                #expect(processor.processInbound(.profile(frame), nowMS: 2, classifier: classifier, sink: &local) == .accepted)
                #expect(processor.state.activeAssociations == 1)
                #expect(processor.ioAssociationState(forActor: actor).recommendedUpdateRateMS == rate)
                guard case .associationChanged = local[0], case .externalRouteActivated = local[1] else {
                    Issue.record("Expected association and external route activation")
                    return
                }
            }
        }
    }
}

private func ratePayload(_ codec: WireCodec, _ write: (inout WireWriter) throws -> Void) throws -> [UInt8] {
    var storage = [UInt8](repeating: 0, count: 512)
    let count = try storage.withUnsafeMutableBufferPointer { buffer in
        var writer = codec.writer(buffer: buffer.baseAddress!, capacity: buffer.count)
        try write(&writer)
        return writer.position
    }
    return Array(storage.prefix(count))
}
