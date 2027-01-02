// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

import Synchronization

/// Everything one probe host counted about the other hosts since the last report.
package struct ProbeReport: Sendable {
    /// The start of the time that the report covers, in milliseconds since 1970.
    package let fromMS: UInt64
    /// The end of that time.
    package let toMS: UInt64
    /// The counts of each sender, by name.
    package let senders: [(name: String, counts: SenderCounts)]
    /// Payloads on a Channel that is not the one of a sender, for example the
    /// Channel of this host. Counted since the start.
    package let unattributed: UInt64
}

/// The ledgers of all senders that one host reads.
package final class ProbeLedger: Sendable {
    /// The most senders that one host reads.
    package static let maximumSenders = 16

    private struct State {
        var senders: [String: SenderLedger]
        var unattributed: UInt64 = 0
        var reportedMS: UInt64
    }

    private let host: String
    private let lateAfterMS: Int64
    private let state: Mutex<State>

    package init(host: String, senders: [String], lateAfterMS: Int64, startedMS: UInt64) {
        self.host = host
        self.lateAfterMS = lateAfterMS
        state = Mutex(State(
            senders: Dictionary(uniqueKeysWithValues: senders.map { ($0, SenderLedger()) }), reportedMS: startedMS
        ))
    }

    /// Counts one payload that arrived on the Channel `channel`.
    package func receive(channel: String?, payload: [UInt8], at now: ProbeInstant) {
        let message = ProbeMessage.decode(payload)
        // An echo of this host's own traffic says nothing about another host.
        if let message, message.sender == host, channel == host { return }
        state.withLock { state in
            guard let channel, state.senders[channel] != nil else {
                state.unattributed += 1
                return
            }
            if let message, message.sender == channel {
                state.senders[channel]?.receive(message, at: now, lateAfterMS: lateAfterMS)
            } else if message == nil {
                state.senders[channel]?.receiveDamaged()
            } else {
                state.senders[channel]?.receiveMisrouted()
            }
        }
    }

    /// Returns the counts since the last report, and starts new ones.
    package func report(at now: ProbeInstant) -> ProbeReport {
        state.withLock { state in
            defer { state.reportedMS = now.wallMS }
            var senders: [(name: String, counts: SenderCounts)] = []
            for name in state.senders.keys.sorted() {
                if let counts = state.senders[name]?.take(at: now) { senders.append((name, counts)) }
            }
            return ProbeReport(
                fromMS: state.reportedMS, toMS: now.wallMS, senders: senders, unattributed: state.unattributed
            )
        }
    }
}
