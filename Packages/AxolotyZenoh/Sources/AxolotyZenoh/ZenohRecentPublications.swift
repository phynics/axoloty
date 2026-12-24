// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// Counts the publications of the last 30 seconds, in steps of one second.
///
/// Zenoh does not say whether a publication arrived, and it finds a lost router
/// late: 9 to 24 seconds after the router stopped reading, in the fault tests.
/// When the router is lost, the publications of this time may be lost too.
struct ZenohRecentPublications {
    static let windowSeconds: UInt64 = 30

    private var counts = [UInt64](repeating: 0, count: Int(windowSeconds) + 1)
    /// The second that each count belongs to.
    private var seconds = [UInt64](repeating: 0, count: Int(windowSeconds) + 1)

    mutating func record(atNanoseconds now: UInt64) {
        let second = now / 1_000_000_000
        let index = Int(second % UInt64(counts.count))
        if seconds[index] != second {
            seconds[index] = second
            counts[index] = 0
        }
        counts[index] += 1
    }

    /// Returns and forgets the publications since 30 seconds before `time`.
    mutating func take(before time: UInt64) -> UInt64 {
        let end = time / 1_000_000_000
        let first = end - min(end, Self.windowSeconds)
        var sum: UInt64 = 0
        for index in counts.indices where seconds[index] >= first { sum += counts[index] }
        removeAll()
        return sum
    }

    mutating func removeAll() {
        for index in counts.indices { counts[index] = 0 }
    }
}
