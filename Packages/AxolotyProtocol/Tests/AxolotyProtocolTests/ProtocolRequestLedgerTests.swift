// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
@testable import AxolotyProtocol
import AxolotyWire

private func id(_ number: UInt8) -> UUID16 {
    UUID16(bytes: (number, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))
}

/// The ID that the object-type copy of Update `number` uses.
private func copyID(_ number: UInt8) -> UUID16 { id(number | 0x80) }

/// Each request has its own source, so a test can see which record is resident.
private func call(_ number: UInt8, timeoutMS: UInt32? = nil) -> ProtocolLocalOperation {
    .call(
        sourceID: id(number), correlationID: id(number), payload: protocolSlice("{}"),
        requestTimeoutMS: timeoutMS, operationName: nil
    )
}

private func update(_ number: UInt8, timeoutMS: UInt32? = nil) -> ProtocolLocalOperation {
    .update(
        sourceID: id(number), correlationID: id(number), payload: protocolSlice("{}"),
        requestTimeoutMS: timeoutMS
    )
}

/// Checks and admits a request, or returns why the ledger refused it.
private func send<let capacity: Int>(
    _ operation: ProtocolLocalOperation, twice: Bool = false, at nowMS: UInt32 = 10,
    to ledger: inout ProtocolRequestLedger<capacity>
) -> ProtocolError.Code? {
    switch ledger.check(operation, publishesTwice: twice, nowMS: nowMS) {
    case .accepted(let request):
        ledger.admit(request, nowMS: nowMS)
        return nil
    case .rejected(let code):
        return code
    }
}

@Suite("Protocol request ledger")
struct ProtocolRequestLedgerTests {
    @Test("the limit stays inside the table", arguments: [(-1, 0), (0, 0), (1, 1), (9, 2)])
    func limitIsClamped(limit: Int, admitted: Int) {
        var ledger = ProtocolRequestLedger<2>(limit: limit)
        for number in 1...3 {
            let rejection = send(call(UInt8(number)), to: &ledger)
            let expected: ProtocolError.Code? = number <= admitted ? nil : .capacityExceeded
            #expect(rejection == expected)
        }
        #expect(ledger.activeCount == admitted)
    }

    @Test("a duplicate is reported before a full table, and a full table before a bad timeout")
    func rejectionOrder() {
        var ledger = ProtocolRequestLedger<1>(limit: 1)
        #expect(send(call(1), to: &ledger) == nil)
        #expect(send(call(1, timeoutMS: 0), to: &ledger) == .duplicate)
        #expect(send(call(2, timeoutMS: 0), to: &ledger) == .capacityExceeded)
        #expect(ledger.cancel(id(1)) == id(1))
        #expect(send(call(2, timeoutMS: 0), to: &ledger) == .deadlineExpired)
    }

    @Test("a check frees nothing, even when only an overdue request makes room")
    func checkDoesNotChangeTheTable() {
        var ledger = ProtocolRequestLedger<1>(limit: 1)
        #expect(send(call(1, timeoutMS: 100), to: &ledger) == nil)
        guard case .accepted(let request) = ledger.check(call(2), publishesTwice: false, nowMS: 110) else {
            Issue.record("the overdue request must make room")
            return
        }
        #expect(ledger.activeCount == 1)
        #expect(ledger.isOverdue(correlationID: id(1), nowMS: 110) == true)

        ledger.admit(request, nowMS: 110)
        #expect(ledger.activeCount == 1)
        #expect(ledger.match(id(1), reply: .returnEvent, nowMS: 110) == .rejected(.correlationMismatch))
        #expect(ledger.match(id(2), reply: .returnEvent, nowMS: 110) == .request(id(2)))
    }

    @Test("a deadline after the clock wraps frees the slot at its exact time")
    func overdueAcrossClockWrap() {
        var ledger = ProtocolRequestLedger<1>(limit: 1)
        #expect(send(call(1, timeoutMS: 100), at: UInt32.max - 10, to: &ledger) == nil)
        #expect(send(call(2), at: UInt32.max, to: &ledger) == .capacityExceeded)
        #expect(send(call(2), at: 88, to: &ledger) == .capacityExceeded)
        #expect(send(call(2), at: 89, to: &ledger) == nil)
    }

    // MARK: - Scoped requests

    @Test("a scoped Update keeps both slots after its deadline, but accepts no reply")
    func scopedRequestIsNotOverdue() {
        var ledger = ProtocolRequestLedger<2>(limit: 2)
        #expect(send(update(1, timeoutMS: 100), twice: true, to: &ledger) == nil)
        #expect(ledger.isOverdue(correlationID: copyID(1), nowMS: 110) == true)
        ledger.markScoped(id(1))

        for wireID in [id(1), copyID(1)] {
            #expect(ledger.isOverdue(correlationID: wireID, nowMS: 110) == false)
            #expect(ledger.match(wireID, reply: .complete, nowMS: 110) == .rejected(.deadlineExpired))
        }
        #expect(send(call(2), at: 110, to: &ledger) == .capacityExceeded)

        // The caller's own expiry pass still ends it.
        #expect(ledger.expire(nowMS: 110) == true)
        #expect(ledger.activeCount == 0)
        #expect(send(call(2), at: 110, to: &ledger) == nil)
    }

    @Test("an answered request gives up its slot only when no scope owns it", arguments: [false, true])
    func scopedAnsweredRequestIsKept(isScoped: Bool) {
        var ledger = ProtocolRequestLedger<1>(limit: 1)
        #expect(send(call(1), to: &ledger) == nil)
        if isScoped { ledger.markScoped(id(1)) }
        ledger.recordReply(.returnEvent, to: id(1))
        let expected: ProtocolError.Code? = isScoped ? .capacityExceeded : nil
        #expect(send(call(2), to: &ledger) == expected)
    }

    // MARK: - Second ID of an Update

    @Test("the second ID of an Update cannot be the ID of another request")
    func secondIDCollision() {
        var ledger = ProtocolRequestLedger<4>(limit: 4)
        #expect(send(call(0x81), to: &ledger) == nil)
        #expect(send(update(1), twice: true, to: &ledger) == .duplicate)
        #expect(ledger.cancel(id(0x81)) == id(0x81))
        #expect(send(update(1), twice: true, to: &ledger) == .duplicate)
        // One topic needs no second ID.
        #expect(send(update(1), to: &ledger) == nil)
    }

    @Test("the second ID leads to the ID of the caller until the request ends")
    func secondIDNamesTheRequest() {
        var ledger = ProtocolRequestLedger<2>(limit: 2)
        #expect(send(update(1), twice: true, to: &ledger) == nil)
        #expect(ledger.match(copyID(1), reply: .complete, nowMS: 10) == .request(id(1)))
        #expect(ledger.cancel(copyID(1)) == id(1))
        #expect(ledger.match(id(1), reply: .complete, nowMS: 10) == .rejected(.duplicate))
        #expect(ledger.match(copyID(1), reply: .complete, nowMS: 10) == .rejected(.duplicate))
        #expect(ledger.cancel(id(1)) == nil)
    }

    // MARK: - Ended requests

    @Test("an ended request is remembered until a new one needs its slot, oldest first")
    func endedRequestsAreReplacedInOrder() {
        var ledger = ProtocolRequestLedger<3>(limit: 1)
        for number in UInt8(1)...3 {
            #expect(send(call(number), to: &ledger) == nil)
            #expect(ledger.cancel(id(number)) == id(number))
        }
        #expect(ledger.match(id(1), reply: .returnEvent, nowMS: 10) == .rejected(.duplicate))
        #expect(ledger.retainsSource(id(1)) == true)

        #expect(send(call(4), to: &ledger) == nil)
        #expect(ledger.match(id(1), reply: .returnEvent, nowMS: 10) == .rejected(.correlationMismatch))
        #expect(ledger.retainsSource(id(1)) == false)
        #expect(ledger.match(id(2), reply: .returnEvent, nowMS: 10) == .rejected(.duplicate))
        #expect(ledger.retainsSource(id(2)) == true)

        ledger.reset()
        #expect(ledger.retainsSource(id(2)) == false)
        #expect(ledger.activeCount == 0)
    }

    @Test("the snapshot lists active requests in admission order")
    func snapshotOrder() {
        var ledger = ProtocolRequestLedger<3>(limit: 3)
        for number in UInt8(1)...3 { #expect(send(call(number), to: &ledger) == nil) }
        #expect(ledger.cancel(id(2)) == id(2))
        #expect(send(call(4), to: &ledger) == nil)

        var projection = ProtocolFixedStateSnapshot<3>()
        ledger.copyActiveIDs(into: &projection)
        #expect(projection.pendingCorrelationCount == 3)
        #expect(projection.pendingCorrelationIDs[0] == id(1))
        #expect(projection.pendingCorrelationIDs[1] == id(3))
        #expect(projection.pendingCorrelationIDs[2] == id(4))
    }
}
