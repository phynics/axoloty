// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
import AxolotyProtocol
import AxolotyWire

@Suite("Owning action batch rollback")
struct ActionRollbackTests {
    @Test("either Advertise write can fail without consuming payload or route space", arguments: [0, 1])
    func retryAdvertise(failingIndex: Int) throws {
        let key = try ProtocolRoutingKey(capability: .advertise, sourceID: .zero)
        var sink = InlineOwnedProtocolActionSink<10, 128>()
        var expected: [OwnedProtocolAction] = []
        func append(_ byte: UInt8, payload: ByteSlice, length: Int) -> Bool {
            let bytes = [UInt8](repeating: byte, count: ProtocolBufferConfig.maxRouteBytes)
            return bytes.withUnsafeBufferPointer { buffer in
                let filter = ByteSlice(bytes: buffer.baseAddress!, length: length)
                let action = BorrowedProtocolAction.publish(BorrowedProtocolPublication(
                    routingKey: key,
                    target: .profile(eventTypeFilter: filter, filterKind: byte == 10 ? .objectType : .direct),
                    payload: payload
                ))
                guard sink.append(action) else { return false }
                expected.append(action.owned())
                return true
            }
        }
        // Leave too little for "CoatyObject", or just enough for it and
        // too little for "com.example.Thing". Both writes share one payload.
        let free = failingIndex == 0 ? 2 : 12
        for byte: UInt8 in 1...8 {
            let length = ProtocolBufferConfig.maxRouteBytes - (byte == 8 ? free : 0)
            #expect(sink.preflight(actionCount: 1) == true)
            #expect(append(byte, payload: protocolSlice("a"), length: length))
        }
        let payload = protocolSlice(
            #"{"object":{"coreType":"CoatyObject","objectType":"com.example.Thing","objectId":"00000000-0000-4000-8000-000000000005"}}"#
        )
        var processor = ProtocolProcessor<2>()
        let before = processor.state
        let outcome = processor.processOutbound(.advertise(sourceID: .zero, payload: payload), sink: &sink)
        #expect(outcome == .rejected(.capacityExceeded))
        #expect(processor.state == before)
        #expect(sink.count == expected.count)
        #expect(sink.remainingCapacity == 2)
        let visible = sink.visit(at: expected.count) { _ in Issue.record("rolled back action visible") }
        #expect(!visible)

        // Fill both remaining slots and every remaining route byte. This
        // payload only fits if the failed Advertise released its bytes.
        let retry = protocolSlice("replacement payload")
        #expect(sink.preflight(actionCount: 2) == true)
        #expect(sink.preflight(actionCount: 1) == false)
        #expect(append(9, payload: retry, length: free - 1))
        #expect(append(10, payload: retry, length: 1))
        #expect(sink.preflight(actionCount: 1) == false)
        var actual: [OwnedProtocolAction] = []
        for index in expected.indices {
            _ = sink.visit(at: index) { action in
                _ = sink.visit(at: 0) { first in
                    #expect(first.owned() == expected[0])
                }
                actual.append(action.owned())
            }
        }
        sink.removeAll()
        #expect(actual == expected)
        #expect(sink.count == 0)
        #expect(sink.remainingCapacity == 10)
    }

    @Test("failed selector and payload copies restore the prefix and reset cancels a partial batch")
    func retryDelivery() throws {
        let key = try ProtocolRoutingKey(capability: .channel, sourceID: .zero)
        var sink = InlineOwnedProtocolActionSink<3, 3>()
        func delivery(_ payload: ByteSlice, selector: ByteSlice = protocolSlice("channel")) -> BorrowedProtocolAction {
            .deliver(BorrowedProtocolDelivery(routingKey: key, deliveryKey: .channel(selector), payload: payload))
        }
        let first = delivery(protocolSlice("a"))
        let next = delivery(protocolSlice("b"))
        #expect(sink.preflight(actionCount: 1) == true)
        #expect(sink.append(first) == true)
        let bytes = [UInt8](repeating: 1, count: 129)
        bytes.withUnsafeBufferPointer { buffer in
            let selector = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            for invalid in [delivery(protocolSlice("c"), selector: selector), delivery(protocolSlice("cd"))] {
                #expect(sink.preflight(actionCount: 2) == true)
                #expect(sink.append(next) == true)
                #expect(sink.append(invalid) == false)
                #expect(sink.count == 1)
                #expect(sink.remainingCapacity == 2)
            }
        }
        #expect(sink.preflight(actionCount: 1) == true)
        #expect(sink.append(delivery(protocolSlice("cd"))) == true)
        #expect(sink.preflight(actionCount: 2) == false)
        #expect(sink.preflight(actionCount: 1) == true)
        sink.removeAll()
        #expect(sink.append(first) == false)
        #expect(sink.preflight(actionCount: 3) == true)
        #expect(sink.append(first) == true)
        sink.removeAll()
        #expect(sink.remainingCapacity == 3)
    }
}
