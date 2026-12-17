// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyProtocol
import AxolotyWire
import Testing

extension ProtocolProcessorTests {
    @Test
    func decodesAdvertiseFiltersBeforeRetainingActions() {
        let payload = protocolSlice(
            #"{"object":{"coreType":"Coaty\u004Fbject","objectType":"com.example.\u0054hing","objectId":"00000000-0000-4000-8000-000000000005"}}"#
        )
        var processor = ProtocolProcessor<2>()
        var sink = InlineOwnedProtocolActionSink<2, 512>()
        let outcome = processor.processOutbound(.advertise(sourceID: .zero, payload: payload), sink: &sink)
        #expect(outcome == .accepted)
        #expect(sink.count == 2)
        var filters: [[UInt8]] = []
        for index in 0..<sink.count {
            _ = sink.visit(at: index) { action in
                if case .publish(let publication) = action,
                   case .profile(let filter?, _) = publication.target {
                    filters.append(filter.ownedBytes())
                }
            }
        }
        #expect(filters == [Array("CoatyObject".utf8), Array("com.example.Thing".utf8)])
    }

    @Test(arguments: [
        #"{"object":{"objectId":"00000000-0000-4000-8000-000000000005","objectType":"com.example.Thing"}}"#,
        #"{"object":{"objectId":"00000000-0000-4000-8000-000000000005","coreType":"Coaty/Object","objectType":"com.example.Thing"}}"#,
        #"{"object":{"objectId":"00000000-0000-4000-8000-000000000005","coreType":"CoatyObject","objectType":"com.example.\u0023Thing"}}"#
    ])
    func invalidAdvertiseFilterLeavesStateAndSinkUnchanged(json: String) {
        var processor = ProtocolProcessor<2>()
        var sink = InlineOwnedProtocolActionSink<2, 512>()
        let before = processor.state
        let result = Array(json.utf8).withUnsafeBufferPointer { bytes in
            processor.processOutbound(.advertise(
                sourceID: .zero, payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
            ), sink: &sink)
        }
        #expect(result == .rejected(.malformedFrame))
        #expect(processor.state == before)
        #expect(sink.count == 0)
    }
}
