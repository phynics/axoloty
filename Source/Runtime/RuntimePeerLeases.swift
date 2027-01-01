// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire

/// The leases of peer objects that have no slot in the processor's table.
///
/// An object has its lease either here or in the processor, never in both. The
/// processor decides what is delivered. This table only remembers when to report
/// the end of a lease (ADR 0028).
struct RuntimePeerLeases {
    struct Key: Hashable {
        let sourceID: UUID16
        let objectID: UUID16
    }

    struct Lease {
        let ownerEpoch: UInt32
        let leaseMS: UInt32
        /// The presence clock, truncated as in the processor.
        var lastSeenMS: UInt32

        /// The wrapping distance to the deadline. Zero or more means reached.
        func overdueMS(at nowMS: UInt32) -> Int32 {
            Int32(bitPattern: nowMS &- (lastSeenMS &+ leaseMS))
        }
    }

    static let defaultCapacity = 4_096

    let capacity: Int
    /// Places that only a displaced lease can take. With one place for each
    /// slot of the object table, every peer that has a slot now can lose it
    /// and keep its lease, also when `capacity` other leases are kept.
    let reserve: Int
    private var leases: [Key: Lease] = [:]

    init(capacity: Int = Self.defaultCapacity, reserve: Int = 0) {
        self.capacity = capacity
        self.reserve = reserve
    }

    var isEmpty: Bool { leases.isEmpty }

    func contains(_ key: Key) -> Bool { leases[key] != nil }

    /// Stores or renews a lease. A new one is refused when the table is full.
    ///
    /// - Parameter displaced: The object had a slot until now, so the runtime
    ///   already said that it reports the end of this lease.
    /// - Returns: Whether the table keeps the lease.
    @discardableResult
    mutating func store(_ lease: Lease, for key: Key, displaced: Bool = false) -> Bool {
        let limit = displaced ? capacity + reserve : capacity
        guard leases[key] != nil || leases.count < limit else { return false }
        leases[key] = lease
        return true
    }

    mutating func remove(_ key: Key) {
        leases.removeValue(forKey: key)
    }

    mutating func removeAll() {
        leases.removeAll()
    }

    /// Gives every lease its full time again, as the processor does on resume.
    mutating func restart(atMS nowMS: UInt32) {
        for key in leases.keys { leases[key]?.lastSeenMS = nowMS }
    }

    /// Removes the leases that ended, and returns them with the oldest first.
    mutating func takeExpired(nowMS: UInt32) -> [Key] {
        guard !leases.isEmpty else { return [] }
        let expired = leases.filter { $0.value.overdueMS(at: nowMS) >= 0 }
        for key in expired.keys { leases.removeValue(forKey: key) }
        return expired.sorted { $0.value.overdueMS(at: nowMS) > $1.value.overdueMS(at: nowMS) }.map(\.key)
    }

    /// Removes and returns the leases of one start of a source.
    mutating func takeLeases(of sourceID: UUID16, ownerEpoch: UInt32) -> [Key] {
        let lost = leases.filter { $0.key.sourceID == sourceID && $0.value.ownerEpoch == ownerEpoch }.map(\.key)
        for key in lost { leases.removeValue(forKey: key) }
        return lost
    }
}
