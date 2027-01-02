// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

/// When a message arrived: on the clock that all hosts share, and on the
/// steady clock of this host.
package struct ProbeInstant: Equatable, Sendable {
    /// Milliseconds since 1970. Compared with the send times of other hosts.
    package let wallMS: UInt64
    /// Milliseconds on a clock that never jumps. Used for silences.
    package let steadyMS: UInt64

    package init(wallMS: UInt64, steadyMS: UInt64) {
        self.wallMS = wallMS
        self.steadyMS = steadyMS
    }
}

/// What one receiver counted for one sender since the previous report.
package struct SenderCounts: Codable, Equatable, Sendable {
    /// The run of the sender that the sequence numbers belong to.
    package var senderRun: UInt64?
    /// The first sequence number that arrived.
    package var first: UInt64?
    /// The highest sequence number that arrived.
    package var last: UInt64?
    /// Messages that arrived intact, on the right Channel and for the first time.
    package var received = 0
    /// Sequence numbers that a later message skipped.
    package var missing = 0
    /// Messages counted as missing before that arrived after all. They can
    /// belong to an earlier report. Lost messages are `missing - recovered`.
    package var recovered = 0
    /// Numbers of a run before the first message that this receiver got from it.
    /// Nobody can say whether they were lost or sent before this receiver was
    /// connected, so they are not missing.
    package var unseen: UInt64 = 0
    /// Messages that took longer than the limit of this probe.
    package var late = 0
    /// Messages that arrived more than once.
    package var duplicate = 0
    /// Messages of a run that already ended, and messages too old to tell
    /// whether they arrived before. They change no other count.
    package var stale = 0
    /// Payloads on this Channel whose checksum or form is wrong.
    package var damaged = 0
    /// Intact payloads on this Channel that name another sender.
    package var misrouted = 0
    /// The longest time without a message, the silence that still goes on included.
    package var longestGapMS: UInt64 = 0
    /// The longest time from sending to arrival. Negative if the clocks differ.
    package var maxDelayMS: Int64?
    /// Arrival and send time of the first message.
    package var firstArrivalMS: UInt64?
    package var firstSentMS: UInt64?
    /// Arrival and send time of the message that was sent last.
    package var newestArrivalMS: UInt64?
    package var newestSentMS: UInt64?

    package init() {}
}

/// The bounded memory of one receiver for one sender.
///
/// A message is **missing** when a later message of the same run arrives first.
/// If it still comes, it is `recovered`. To tell this from a duplicate, the
/// ledger keeps one bit for each of the last 1,024 numbers, which is 102 seconds
/// at 10 messages per second. A new run starts a new count at the first message
/// that arrives, so a restart never counts as missing messages.
package struct SenderLedger: Sendable {
    /// How many of the latest numbers the ledger can tell apart.
    package static let windowBits: UInt64 = 1_024

    private var run: UInt64?
    private var baseline: UInt64 = 0
    private var highest: UInt64 = 0
    private var seen = [UInt64](repeating: 0, count: Int(windowBits / 64))
    private var lastArrivalSteadyMS: UInt64?
    private var counts = SenderCounts()

    package init() {}

    /// Counts one intact message that arrived on the Channel of its sender.
    package mutating func receive(_ message: ProbeMessage, at now: ProbeInstant, lateAfterMS: Int64) {
        noteArrival(at: now)
        if let run, message.run < run {
            counts.stale += 1
            return
        }
        if message.run != run {
            begin(message)
        } else if message.sequence > highest {
            counts.missing += Int(message.sequence - highest - 1)
            advance(to: message.sequence)
        } else if highest - message.sequence >= Self.windowBits {
            counts.stale += 1
            return
        } else if contains(message.sequence) {
            counts.duplicate += 1
            return
        } else {
            mark(message.sequence)
            if message.sequence > baseline { counts.recovered += 1 }
        }
        noteMessage(message, at: now, lateAfterMS: lateAfterMS)
    }

    /// Counts a payload on this Channel that no probe sent like this.
    package mutating func receiveDamaged() { counts.damaged += 1 }

    /// Counts an intact payload of another sender on this Channel.
    package mutating func receiveMisrouted() { counts.misrouted += 1 }

    /// Returns the counts since the last call, and starts new ones.
    package mutating func take(at now: ProbeInstant) -> SenderCounts {
        if let lastArrivalSteadyMS {
            counts.longestGapMS = max(counts.longestGapMS, now.steadyMS - min(lastArrivalSteadyMS, now.steadyMS))
        }
        counts.senderRun = run
        defer { counts = SenderCounts() }
        return counts
    }

    private mutating func begin(_ message: ProbeMessage) {
        run = message.run
        baseline = message.sequence
        highest = message.sequence
        for index in seen.indices { seen[index] = 0 }
        mark(message.sequence)
        counts.unseen += message.sequence - min(1, message.sequence)
        // Numbers of an earlier run do not belong to the same range.
        counts.first = nil
        counts.last = nil
    }

    private mutating func advance(to sequence: UInt64) {
        if sequence - highest >= Self.windowBits {
            for index in seen.indices { seen[index] = 0 }
        } else {
            for skipped in (highest + 1)..<sequence { unmark(skipped) }
        }
        mark(sequence)
        highest = sequence
    }

    private mutating func noteArrival(at now: ProbeInstant) {
        if let lastArrivalSteadyMS {
            counts.longestGapMS = max(counts.longestGapMS, now.steadyMS - min(lastArrivalSteadyMS, now.steadyMS))
        }
        lastArrivalSteadyMS = now.steadyMS
    }

    private mutating func noteMessage(_ message: ProbeMessage, at now: ProbeInstant, lateAfterMS: Int64) {
        let delay = Int64(now.wallMS) - Int64(clamping: message.sentMS)
        counts.received += 1
        if delay > lateAfterMS { counts.late += 1 }
        counts.maxDelayMS = max(counts.maxDelayMS ?? delay, delay)
        if counts.first == nil { counts.first = message.sequence }
        counts.last = highest
        if counts.firstArrivalMS == nil {
            counts.firstArrivalMS = now.wallMS
            counts.firstSentMS = message.sentMS
        }
        if message.sentMS >= counts.newestSentMS ?? 0 {
            counts.newestArrivalMS = now.wallMS
            counts.newestSentMS = message.sentMS
        }
    }

    private func contains(_ sequence: UInt64) -> Bool {
        let bit = sequence % Self.windowBits
        return seen[Int(bit / 64)] & (1 << (bit % 64)) != 0
    }

    private mutating func mark(_ sequence: UInt64) {
        let bit = sequence % Self.windowBits
        seen[Int(bit / 64)] |= 1 << (bit % 64)
    }

    private mutating func unmark(_ sequence: UInt64) {
        let bit = sequence % Self.windowBits
        seen[Int(bit / 64)] &= ~(1 << (bit % 64))
    }
}
