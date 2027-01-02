// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire

/// Keeps the outstanding requests of one ``ProtocolProcessor``.
///
/// The ledger owns every rule about a request record. The processor calls the
/// checks before it asks the sink, and makes the changes only after the sink
/// has accepted every action. The state generation stays in the processor.
///
/// The type is not copyable, so that no call can copy the table.
struct ProtocolRequestLedger<let capacity: Int>: ~Copyable {
    enum ReplyMatch: Equatable {
        /// The reply answers this request. The ID is the caller's original one.
        case request(UUID16)
        case rejected(ProtocolError.Code)
    }

    enum Admission {
        case accepted(NewRequest)
        case rejected(ProtocolError.Code)
    }

    /// A request that passed ``check(_:publishesTwice:nowMS:)`` and is not in
    /// the table yet.
    struct NewRequest {
        fileprivate let record: Record
        fileprivate let isPaired: Bool

        /// Correlation of the object-type copy of an Update.
        var secondID: UUID16? { isPaired ? pairedID(record.id) : nil }
    }

    fileprivate struct Record {
        var id = UUID16.zero
        var sourceID = UUID16.zero
        var deadlineMS: UInt32?
        var state: State = .free
        /// A Complete or Return arrived.
        var isAnswered = false
        /// A scoped call owns the request and ends it.
        var isScoped = false

        var isActive: Bool {
            if case .active = state { return true }
            return false
        }

        // Both wire IDs belong to the request the caller submitted.
        var requestID: UUID16 {
            if case .active(.objectTypeUpdate) = state { return pairedID(id) }
            return id
        }
    }

    fileprivate enum State {
        case free
        case active(Kind)
        case expired
        case cancelled
    }

    fileprivate enum Kind {
        case discover
        case query
        case update
        case objectTypeUpdate
        case call
    }

    /// Kept in admission order, so the first match is the oldest.
    private var records: InlineArray<capacity, Record> = InlineArray(repeating: Record())
    private var limit: Int

    init(limit: Int) {
        self.limit = min(max(0, limit), capacity)
    }

    /// Constrain an empty ledger during processor construction. Initializing
    /// the inline records in place avoids a ledger-sized debug stack temporary.
    mutating func limitRequests(to maximum: Int) {
        limit = min(max(0, maximum), limit)
    }

    // MARK: - Projections

    var activeCount: Int {
        var count = 0
        for index in 0..<capacity where records[index].isActive { count += 1 }
        return count
    }

    func copyActiveIDs(into projection: inout ProtocolFixedStateSnapshot<capacity>) {
        for index in 0..<capacity where records[index].isActive { projection.appendPending(records[index].id) }
    }

    /// Static callers can send without advertising. Retain the source through
    /// cancellation and expiry while the record is resident.
    func retainsSource(_ sourceID: UUID16) -> Bool {
        for index in 0..<capacity {
            if case .free = records[index].state { continue }
            if records[index].sourceID == sourceID { return true }
        }
        return false
    }

    /// Checks whether admitting another request may expire this one.
    func isOverdue(correlationID: UUID16, nowMS: UInt32) -> Bool {
        for index in 0..<capacity where records[index].id == correlationID {
            if isOverdue(at: index, nowMS: nowMS) { return true }
        }
        return false
    }

    // MARK: - Replies

    /// Finds the request that a reply answers, without changing it.
    func match(_ correlationID: UUID16, reply: ProtocolCapability, nowMS: UInt32) -> ReplyMatch {
        for index in 0..<capacity where records[index].id == correlationID {
            switch records[index].state {
            case .free: continue
            case .cancelled: return .rejected(.duplicate)
            case .expired: return .rejected(.deadlineExpired)
            case .active(let kind):
                if let deadlineMS = records[index].deadlineMS, hasReached(deadlineMS: deadlineMS, nowMS: nowMS) {
                    return .rejected(.deadlineExpired)
                }
                guard Self.accepts(reply: reply, for: kind) else { return .rejected(.correlationMismatch) }
                return .request(records[index].requestID)
            }
        }
        return .rejected(.correlationMismatch)
    }

    /// Notes a delivered reply. Only a Complete or Return answers its request;
    /// a Discover or Query stays open for more replies.
    mutating func recordReply(_ reply: ProtocolCapability, to requestID: UUID16) {
        guard reply == .complete || reply == .returnEvent else { return }
        for index in 0..<capacity where records[index].requestID == requestID {
            records[index].isAnswered = true
        }
    }

    // MARK: - Admission

    /// Checks a new request without changing the table.
    ///
    /// ``freeSlots(_:nowMS:)`` can free every overdue or reclaimable request,
    /// so only the others take room from the new one.
    ///
    /// - Parameter publishesTwice: Whether the operation has a second topic.
    ///   An Update then needs a second ID and a second slot.
    func check(_ operation: ProtocolLocalOperation, publishesTwice: Bool, nowMS: UInt32) -> Admission {
        guard let id = operation.correlationID else { return .rejected(.invalidCorrelation) }
        let isPaired = operation.capability == .update && publishesTwice
        let copyID = isPaired ? pairedID(id) : id
        var kept = 0
        for index in 0..<capacity {
            if case .free = records[index].state { continue }
            if records[index].id == id || records[index].id == copyID { return .rejected(.duplicate) }
            if records[index].isActive, !isOverdue(at: index, nowMS: nowMS), !isReclaimable(at: index) { kept += 1 }
        }
        guard kept + (isPaired ? 2 : 1) <= limit else { return .rejected(.capacityExceeded) }
        let deadlineMS: UInt32?
        if let timeout = operation.requestTimeoutMS {
            guard timeout > 0, timeout <= UInt32(Int32.max) else { return .rejected(.deadlineExpired) }
            deadlineMS = nowMS &+ timeout
        } else {
            deadlineMS = nil
        }
        let record = Record(
            id: id, sourceID: operation.sourceID, deadlineMS: deadlineMS,
            state: .active(Self.kind(for: operation.capability))
        )
        return .accepted(NewRequest(record: record, isPaired: isPaired))
    }

    /// Adds a request that ``check(_:publishesTwice:nowMS:)`` accepted at the
    /// same time and with no change in between.
    mutating func admit(_ request: NewRequest, nowMS: UInt32) {
        freeSlots(request.isPaired ? 2 : 1, nowMS: nowMS)
        append(request.record)
        guard request.isPaired else { return }
        var copy = request.record
        copy.id = pairedID(copy.id)
        copy.state = .active(.objectTypeUpdate)
        append(copy)
    }

    /// Keeps the slots of this request when a new one needs room.
    mutating func markScoped(_ requestID: UUID16) {
        for index in 0..<capacity where records[index].isActive && records[index].requestID == requestID {
            records[index].isScoped = true
        }
    }

    // MARK: - Ending requests

    /// Expires every request past its deadline and reports whether there was one.
    mutating func expire(nowMS: UInt32) -> Bool {
        var expired = false
        for index in 0..<capacity {
            guard records[index].isActive,
                  let deadlineMS = records[index].deadlineMS,
                  hasReached(deadlineMS: deadlineMS, nowMS: nowMS) else { continue }
            records[index].state = .expired
            expired = true
        }
        return expired
    }

    /// Cancels the request that either of its wire IDs names.
    /// - Returns: The caller's original ID, or nil for an inactive correlation.
    mutating func cancel(_ correlationID: UUID16) -> UUID16? {
        for index in 0..<capacity where records[index].id == correlationID {
            guard records[index].isActive else { continue }
            let requestID = records[index].requestID
            for slot in 0..<capacity where records[slot].isActive && records[slot].requestID == requestID {
                records[slot].state = .cancelled
            }
            return requestID
        }
        return nil
    }

    /// Forgets every request.
    mutating func reset() {
        for index in 0..<capacity { records[index] = Record() }
    }

    // MARK: - Slots

    /// Makes room for an admitted request: first from every request past its
    /// deadline, then from the oldest answered Calls and Updates.
    private mutating func freeSlots(_ needed: Int, nowMS: UInt32) {
        var available = limit - activeCount
        guard available < needed else { return }
        for index in 0..<capacity where isOverdue(at: index, nowMS: nowMS) {
            records[index].state = .expired
            available += 1
        }
        for oldest in 0..<capacity where available < needed && isReclaimable(at: oldest) {
            let requestID = records[oldest].requestID
            for index in 0..<capacity where records[index].isActive && records[index].requestID == requestID {
                records[index] = Record()
                available += 1
            }
        }
    }

    /// Appends a record in place of a free one or else the oldest terminal one.
    private mutating func append(_ record: Record) {
        var replaced: Int?
        for index in 0..<capacity {
            if case .free = records[index].state {
                replaced = index
                break
            }
            if replaced == nil, !records[index].isActive { replaced = index }
        }
        guard let replaced else { return }
        for index in replaced..<(capacity - 1) { records[index] = records[index + 1] }
        records[capacity - 1] = record
    }

    /// Only a Call or Update is ever marked answered.
    private func isReclaimable(at index: Int) -> Bool {
        records[index].isActive && records[index].isAnswered && !records[index].isScoped
    }

    private func isOverdue(at index: Int, nowMS: UInt32) -> Bool {
        guard records[index].isActive, !records[index].isScoped,
              let deadlineMS = records[index].deadlineMS else { return false }
        return hasReached(deadlineMS: deadlineMS, nowMS: nowMS)
    }

    private static func kind(for capability: ProtocolCapability) -> Kind {
        switch capability {
        case .discover: return .discover
        case .query: return .query
        case .update: return .update
        case .call: return .call
        default: return .discover
        }
    }

    private static func accepts(reply: ProtocolCapability, for kind: Kind) -> Bool {
        switch (kind, reply) {
        case (.discover, .resolve), (.query, .retrieve),
             (.update, .complete), (.objectTypeUpdate, .complete), (.call, .returnEvent):
            return true
        default:
            return false
        }
    }
}

/// Compares truncated monotonic times, which stay comparable across a wrap
/// while they are less than half the range apart.
func hasReached(deadlineMS: UInt32, nowMS: UInt32) -> Bool {
    Int32(bitPattern: nowMS &- deadlineMS) >= 0
}

// A reversible mapping keeps the caller's UUID recoverable without another
// table. The flipped bit is outside the UUID version and variant fields.
// Admission checks both IDs against active and retained terminal records.
private func pairedID(_ id: UUID16) -> UUID16 {
    var bytes = id.bytes
    bytes.0 ^= 0x80
    return UUID16(bytes: bytes)
}
