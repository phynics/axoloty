// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyProtocol
import AxolotyWire
import Testing

extension ProtocolProcessorTests {
    @Test(arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func rejectsForeignProfileBeforeIoValueDelivery(profile: WireProfile) throws {
        var processor = ProtocolProcessor<2>(wireCodec: WireCodec(profile: profile))
        var sink = InlineProtocolActionSink<2>()
        let foreignPrefix = profile == .coaty3JSON ? "axoloty/1" : "coaty/3"
        let route = "\(foreignPrefix)/test/IOV/00000000-0000-4000-8000-000000000001"
        let before = processor.state
        let outcome = try withBorrowedFrame(topic: route, payload: "0") { frame in
            processor.processInbound(.profile(frame), nowMS: 10, sink: &sink)
        }
        #expect(outcome == .rejected(.malformedFrame))
        #expect(processor.state == before)
        #expect(sink.count == 0)
    }
}
