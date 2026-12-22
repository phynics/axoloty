// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyProtocol
import AxolotyWire
import Testing

private let noncanonicalObject: StaticString = #"{"object":{"coreType":"CoatyObject","objectType":"com.example.Thing"}}"#

/// The wire ID of request `number`, or the one its object-type Update copy uses.
private func correlation(_ number: Int, copy: Bool = false) -> String {
    "\(copy ? "8" : "0")0000000-0000-4000-8000-00000000000\(number)"
}

private struct RequestLedger<let capacity: Int>: ~Copyable {
    var processor = ProtocolProcessor<capacity>()

    mutating func send(
        _ capability: ProtocolCapability, _ number: Int, payload: StaticString = "{}",
        timeoutMS: UInt32? = nil, nowMS: UInt32 = 10, actions: Int = 2
    ) throws -> ProtocolProcessOutcome {
        let operation = try ProtocolLocalOperation(
            capability: capability, sourceID: .zero, correlationID: UUID16(parsing: correlation(number)),
            payload: protocolSlice(payload), requestTimeoutMS: timeoutMS,
            operationName: capability == .call ? protocolSlice("read") : nil
        )
        if actions == 1 {
            var sink = InlineProtocolActionSink<1>()
            return processor.processOutbound(operation, nowMS: nowMS, sink: &sink)
        }
        var sink = InlineProtocolActionSink<2>()
        return processor.processOutbound(operation, nowMS: nowMS, sink: &sink)
    }

    mutating func reply(
        _ event: String, _ number: Int, copy: Bool = false, nowMS: UInt32 = 10
    ) throws -> ProtocolProcessOutcome {
        try withResponseFrame(correlation: correlation(number, copy: copy), event: event) { frame in
            var sink = InlineProtocolActionSink<1>()
            return processor.processInbound(.profile(frame), nowMS: nowMS, sink: &sink)
        }
    }
}

struct ProtocolProcessorRequestReclaimTests {
    @Test("A full ledger admits a Call by freeing the oldest answered one")
    func oldestAnsweredCallIsFreed() throws {
        var ledger = RequestLedger<2>()
        #expect(try ledger.send(.call, 1) == .accepted)
        #expect(try ledger.send(.call, 2) == .accepted)
        #expect(try ledger.reply("RTN", 2) == .accepted)
        #expect(try ledger.reply("RTN", 1) == .accepted)
        #expect(try ledger.reply("RTN", 1) == .accepted)

        // Age counts from admission, not from the reply.
        #expect(try ledger.send(.call, 3) == .accepted)
        #expect(try ledger.reply("RTN", 1) == .rejected(.correlationMismatch))
        #expect(try ledger.reply("RTN", 2) == .accepted)
        #expect(try ledger.send(.call, 4) == .accepted)
        #expect(try ledger.reply("RTN", 2) == .rejected(.correlationMismatch))

        let full = ledger.processor.state
        #expect(try ledger.send(.call, 5) == .rejected(.capacityExceeded))
        #expect(ledger.processor.state == full)
        #expect(try ledger.reply("RTN", 3) == .accepted)
        #expect(try ledger.reply("RTN", 4) == .accepted)
    }

    @Test("Age follows admission order after slots were reused")
    func ageSurvivesSlotReuse() throws {
        var ledger = RequestLedger<3>()
        for number in 1...3 { #expect(try ledger.send(.call, number) == .accepted) }
        #expect(ledger.processor.cancel(correlationID: try #require(UUID16(parsing: correlation(1)))) == true)
        #expect(try ledger.send(.call, 4) == .accepted)
        for number in [4, 3, 2] { #expect(try ledger.reply("RTN", number) == .accepted) }

        #expect(try ledger.send(.call, 5) == .accepted)
        #expect(try ledger.reply("RTN", 2) == .rejected(.correlationMismatch))
        #expect(try ledger.send(.call, 6) == .accepted)
        #expect(try ledger.reply("RTN", 3) == .rejected(.correlationMismatch))
        #expect(try ledger.reply("RTN", 4) == .accepted)
    }

    @Test("An answered Discover or Query keeps its slot", arguments: [
        (ProtocolCapability.discover, "RSV"), (.query, "RTV")
    ])
    func openEndedRequestsAreKept(capability: ProtocolCapability, event: String) throws {
        var ledger = RequestLedger<1>()
        #expect(try ledger.send(capability, 1) == .accepted)
        #expect(try ledger.reply(event, 1) == .accepted)
        #expect(try ledger.send(.call, 2) == .rejected(.capacityExceeded))
        #expect(try ledger.reply(event, 1) == .accepted)
    }

    @Test("A passed deadline frees a slot before an answered Call does")
    func passedDeadlineIsFreedFirst() throws {
        var ledger = RequestLedger<2>()
        #expect(try ledger.send(.call, 1) == .accepted)
        #expect(try ledger.reply("RTN", 1) == .accepted)
        #expect(try ledger.send(.discover, 2, timeoutMS: 100) == .accepted)

        #expect(try ledger.send(.query, 3, nowMS: 110) == .accepted)
        #expect(try ledger.reply("RTN", 1, nowMS: 110) == .accepted)
        #expect(try ledger.reply("RSV", 2, nowMS: 110) == .rejected(.correlationMismatch))
        #expect(ledger.processor.state.pendingCorrelations == 2)
    }

    @Test("Both wire IDs of an answered Update are freed together", arguments: [false, true])
    func pairedUpdateIsFreedWhole(copy: Bool) throws {
        var ledger = RequestLedger<3>()
        #expect(try ledger.send(.update, 1, payload: noncanonicalObject) == .accepted)
        #expect(try ledger.send(.discover, 2) == .accepted)
        #expect(try ledger.send(.update, 3, payload: noncanonicalObject) == .rejected(.capacityExceeded))
        #expect(try ledger.reply("CPL", 1, copy: copy) == .accepted)

        // A request the sink refuses must not cost the answered one its slots.
        let before = ledger.processor.state
        #expect(try ledger.send(.update, 3, payload: noncanonicalObject, actions: 1) == .rejected(.capacityExceeded))
        #expect(ledger.processor.state == before)
        #expect(try ledger.reply("CPL", 1, copy: !copy) == .accepted)

        #expect(try ledger.send(.call, 4) == .accepted)
        #expect(ledger.processor.state.pendingCorrelations == 2)
        #expect(try ledger.reply("CPL", 1) == .rejected(.correlationMismatch))
        #expect(try ledger.reply("CPL", 1, copy: true) == .rejected(.correlationMismatch))
        #expect(try ledger.reply("RSV", 2) == .accepted)
    }

    @Test("A two-slot Update can free two answered Calls")
    func pairedUpdateFreesTwoCalls() throws {
        var ledger = RequestLedger<2>()
        for number in 1...2 {
            #expect(try ledger.send(.call, number) == .accepted)
            #expect(try ledger.reply("RTN", number) == .accepted)
        }
        #expect(try ledger.send(.update, 3, payload: noncanonicalObject) == .accepted)
        #expect(try ledger.reply("CPL", 3) == .accepted)
        #expect(try ledger.reply("CPL", 3, copy: true) == .accepted)
    }
}
