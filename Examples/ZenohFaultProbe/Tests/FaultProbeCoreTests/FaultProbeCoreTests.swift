// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

import FaultProbeCore
import Testing

private func message(_ sequence: UInt64, run: UInt64 = 1, sentMS: UInt64 = 0) -> ProbeMessage {
    ProbeMessage(sender: "a1", run: run, sequence: sequence, sentMS: sentMS)
}

private func instant(_ milliseconds: UInt64) -> ProbeInstant {
    ProbeInstant(wallMS: milliseconds, steadyMS: milliseconds)
}

private func counts(of messages: [ProbeMessage]) -> SenderCounts {
    var ledger = SenderLedger()
    for message in messages { ledger.receive(message, at: instant(0), lateAfterMS: 2_000) }
    return ledger.take(at: instant(0))
}

@Suite struct ProbeMessageTests {
    @Test(arguments: [0, 200, 30_000]) func roundTrip(bodyBytes: Int) throws {
        let original = ProbeMessage(sender: "a1", run: 7, sequence: 300, sentMS: 1_798_000_000_000)
        let payload = try original.payload(bodyBytes: bodyBytes)
        #expect(ProbeMessage.decode(payload) == original)
        #expect(payload.count >= bodyBytes)
    }

    @Test func everyChangedByteIsDamage() throws {
        let payload = try message(5).payload(bodyBytes: 100)
        for index in payload.indices {
            var damaged = payload
            damaged[index] ^= 0x10
            #expect(ProbeMessage.decode(damaged) == nil, "byte \(index)")
        }
        #expect(ProbeMessage.decode(Array(payload.dropLast())) == nil)
        #expect(ProbeMessage.decode(payload + [0]) == nil)
        #expect(ProbeMessage.decode([]) == nil)
    }
}

@Suite struct SenderLedgerTests {
    @Test func aSkippedNumberIsMissing() {
        let result = counts(of: [message(1), message(2), message(5)])
        #expect(result.received == 3)
        #expect(result.missing == 2)
        #expect(result.first == 1)
        #expect(result.last == 5)
    }

    @Test func aLateNumberIsRecoveredOnce() {
        let result = counts(of: [message(1), message(4), message(3), message(3), message(4)])
        #expect(result.missing == 2)
        #expect(result.recovered == 1)
        #expect(result.duplicate == 2)
        #expect(result.received == 3)
        #expect(result.last == 4)
    }

    @Test func aRestartedSenderLosesNothing() {
        let result = counts(of: [message(5_000), message(5_001), message(3, run: 2), message(4, run: 2)])
        #expect(result.missing == 0)
        #expect(result.unseen == 4_999 + 2)
        #expect(result.senderRun == 2)
        #expect(result.first == 3)
    }

    @Test func aMessageOfAnEndedRunChangesNothing() {
        let result = counts(of: [message(900), message(1, run: 2), message(901), message(2, run: 2)])
        #expect(result.stale == 1)
        #expect(result.missing == 0)
        #expect(result.last == 2)
    }

    @Test func numbersBeforeTheFirstAreNotRecovered() {
        let result = counts(of: [message(10), message(9), message(11)])
        #expect(result.recovered == 0)
        #expect(result.missing == 0)
        #expect(result.received == 3)
    }

    @Test func aGapLongerThanTheWindowForgetsOldNumbers() {
        let result = counts(of: [message(1), message(3_000), message(1), message(2_999)])
        #expect(result.missing == 2_998)
        #expect(result.stale == 1)
        #expect(result.recovered == 1)
    }

    @Test func theLongestGapIncludesTheSilenceThatGoesOn() {
        var ledger = SenderLedger()
        ledger.receive(message(1), at: instant(1_000), lateAfterMS: 2_000)
        ledger.receive(message(2), at: instant(1_400), lateAfterMS: 2_000)
        #expect(ledger.take(at: instant(1_500)).longestGapMS == 400)
        let silent = ledger.take(at: instant(4_500))
        #expect(silent.longestGapMS == 3_100)
        #expect(silent.received == 0)
        #expect(silent.firstArrivalMS == nil)
    }

    @Test func latenessUsesTheSendTime() {
        var ledger = SenderLedger()
        ledger.receive(message(1, sentMS: 1_000), at: instant(3_000), lateAfterMS: 2_000)
        ledger.receive(message(2, sentMS: 1_100), at: instant(3_101), lateAfterMS: 2_000)
        let result = ledger.take(at: instant(3_200))
        #expect(result.late == 1)
        #expect(result.maxDelayMS == 2_001)
        #expect(result.firstSentMS == 1_000)
        #expect(result.newestSentMS == 1_100)
    }
}

@Suite struct ProbeLedgerTests {
    private func payload(_ sender: String, _ sequence: UInt64) throws -> [UInt8] {
        try ProbeMessage(sender: sender, run: 1, sequence: sequence, sentMS: 0).payload(bodyBytes: 64)
    }

    @Test func wrongChannelAndDamageBelongToTheChannel() throws {
        let ledger = ProbeLedger(host: "b1", senders: ["a1", "a2"], lateAfterMS: 2_000, startedMS: 0)
        ledger.receive(channel: "a1", payload: try payload("a1", 1), at: instant(1))
        ledger.receive(channel: "a1", payload: try payload("a2", 1), at: instant(2))
        ledger.receive(channel: "a1", payload: [0xA0], at: instant(3))
        // On the Channel of this host: a stray message, and its own echo.
        ledger.receive(channel: "b1", payload: try payload("a1", 2), at: instant(4))
        ledger.receive(channel: "b1", payload: try payload("b1", 1), at: instant(5))
        let report = ledger.report(at: instant(1_000))
        #expect(report.senders.map(\.name) == ["a1", "a2"])
        #expect(report.senders.first?.counts.received == 1)
        #expect(report.senders.first?.counts.misrouted == 1)
        #expect(report.senders.first?.counts.damaged == 1)
        #expect(report.senders.last?.counts == SenderCounts())
        #expect(report.unattributed == 1)
        #expect(ledger.report(at: instant(2_000)).fromMS == 1_000)
    }
}
