// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire

/// A single consumer of bounded, ordered host observations. Experimental.
/// Decode on the caller's task and check the generation again after suspension.
@_spi(AxolotyExperimental)
public struct RuntimeOrderedReader: Sendable {
    /// One peer's object in this runtime's namespace.
    public struct Key: Hashable, Sendable {
        /// The peer that supplied the envelope.
        public let sourceID: UUID16
        /// The identifier within the envelope.
        public let objectID: UUID16
    }

    /// Reader-local limits. All must fit the runtime's experimental bounds.
    public struct Limits: Sendable {
        /// Maximum simultaneous keys, including withdrawal fences.
        public let keys: Int
        /// Maximum unread batches, including round and transport markers.
        public let batches: Int
        /// Maximum unread changes, counting each removed key separately.
        public let changes: Int
        /// Maximum logical envelope bytes, including an open request.
        public let bytes: Int

        /// Creates limits checked together at registration.
        /// - Parameters:
        ///   - keys: Between 1 and 512.
        ///   - batches: Between 1 and 512.
        ///   - changes: Between 1 and 1,024.
        ///   - bytes: Between 1 and 8 MiB.
        public init(keys: Int = 256, batches: Int = 64, changes: Int = 512, bytes: Int = 131_072) {
            self.keys = keys
            self.batches = batches
            self.changes = changes
            self.bytes = bytes
        }
    }

    /// The slot observed when this announcement committed.
    public enum Tracking: Sendable, Equatable {
        /// No slot was available.
        case untracked
        /// A slot without a managed expiry.
        case tracked
        /// The processor manages a lease.
        case leased
    }

    /// Why existing membership ended.
    public enum Removal: Sendable, Equatable {
        /// The owner withdrew these objects, or left. An owner that leaves names
        /// its own source ID, and all its objects in this reader end.
        case withdrawn
        /// A new announcement no longer matched the type list.
        case replaced
        /// The lease ended without a refresh. The object can be one without a slot.
        case expired
        /// The binding reported loss of the owning host.
        case hostLost
    }

    /// The exhausted reservation that invalidated this reader.
    public enum Limit: Sendable, Equatable {
        /// The reader cannot retain another key.
        case keys
        /// Its unread queue is full.
        case batches
        /// This whole change set cannot fit.
        case changes
        /// The reader's encoded byte limit was reached.
        case bytes
        /// All readers of this runtime together reached a key, change or byte limit.
        case shared
    }

    /// One atomic observation. A round result never proves completeness.
    public enum Change: Sendable, Equatable {
        /// A new delivery with its tracking state at commit.
        case announced(Key, Tracking)
        /// A silent renewal of a known lease. No replacement content.
        case renewed(Key, receiptMS: UInt32, leaseMS: Int, ownerEpoch: Int)
        /// An answer in the current round. No lease assertion.
        case answered(Key)
        /// A candidate on the selected Channel. Validate the reading before use.
        case reading(Key)
        /// Loss of a tracking slot alone says nothing about peer liveness.
        case displaced(Key)
        /// One batch without duplicates. Named objects come first, in wire order.
        case removed([Key], Removal)
        /// This round retained its last distinct answer identity. Further identities may repeat.
        case repeatCacheFull
        /// Link repetition suppressed this identity before object-type filtering.
        case repeatSuppressed(Key)
        /// The Discover was admitted. Its deadline is exclusive.
        case started(deadlineMS: UInt64)
        /// A deadline, caller completion or cancellation retired the request.
        case ended(RoundEnd)
        /// Invalidate the old generation, including any round in flight.
        case interrupted
        /// The transport is usable again. No peer evidence is restored.
        case resumed
        /// One terminal loss report. Discard the previous projection.
        case gap(Limit)
        /// The runtime failed. This is terminal.
        case failed
        /// The runtime is stopping. This is terminal.
        case stopped
    }

    /// Why an admitted round stopped accepting answers.
    public enum RoundEnd: Sendable, Equatable {
        /// The caller ended the window.
        case completed
        /// The deadline passed.
        case deadline
        /// The request was explicitly cancelled.
        case cancelled
    }

    /// An input committed by the executor. Ordinals order inputs even at equal times.
    public struct Batch: Sendable {
        /// The attachment, unique within this runtime.
        public let lifetime: UUID16
        /// Local sequence number. A reset or gap can discard unread numbers.
        public let ordinal: UInt64
        /// Changes on interruption, even if the transport reuses a session.
        public let generation: UInt64
        /// The start ordinal of the affected Discover, when present.
        public let round: UInt64?
        /// The executor's extended monotonic time in milliseconds.
        public let commitMS: UInt64
        /// The observed change.
        public let change: Change
        /// The original owned envelope and binding receipt time for deliveries.
        public let event: RuntimeEventValue?
    }

    /// The result of waiting for a batch up to an exclusive commit time.
    public enum ReadResult: Sendable {
        /// A committed change or a terminal marker.
        case batch(Batch)
        /// No earlier change was available. The attachment stays open.
        case deadline
        /// The attachment has ended and any terminal marker has been consumed.
        case end
    }

    /// Logical retention across the ordered readers of one host.
    public struct Snapshot: Sendable, Equatable {
        /// Attached readers, including idle ones.
        public let registrations: Int
        /// Membership entries including keys fenced during discovery.
        public let keys: Int
        /// Committed batches awaiting a read.
        public let batches: Int
        /// Unread changes, counting each key of a removal separately.
        public let changes: Int
        /// Encoded bytes charged for unread deliveries and active Discover payloads.
        public let bytes: Int
        /// Open Discover requests, each with one deadline.
        public let rounds: Int
        /// Outstanding reads with a time limit.
        public let timedReads: Int
        /// Whether the executor has scheduled a shared reader timer.
        public let hasDeadlineTask: Bool
        /// Distinct answers retained for repetition of active reader requests.
        public let repeatEntries: Int
    }

    /// A refused reader operation.
    public enum Failure: Error, Equatable {
        /// An empty or oversized interest or an unsupported limit.
        case invalidConfiguration
        /// The borrowed runtime or this attachment is unavailable.
        case unavailable
        /// Another read or another Discover is already outstanding.
        case busy
        /// Admission would exceed an attachment or queue reservation.
        case capacityExceeded
        /// The request was refused before starting a round.
        case rejected(RuntimeReceipt)
    }

    let executor: ProtocolExecutor
    let token: OrderedReaderToken

    /// Waits for the next batch, ending the attachment on task cancellation.
    /// - Returns: One committed batch or nil after termination.
    /// - Throws: `Failure.busy` if another read is suspended.
    public func next() async throws(Failure) -> Batch? {
        guard case .batch(let batch) = try await read(untilMS: nil) else { return nil }
        return batch
    }

    /// Samples the same monotonic clock as the batch commit times.
    public var nowMS: UInt64 { executor.presenceClock.nowMS() }

    /// Reads a batch committed before the deadline, even if the caller resumes later.
    /// Later batches stay queued. Terminal markers take precedence over the deadline.
    /// Cancelling the task still ends the attachment.
    /// - Parameter untilMS: Exclusive absolute time on the reader clock, in milliseconds.
    /// - Returns: A batch, a nonterminal deadline, or the end of the attachment.
    /// - Throws: `Failure.busy` if another read is suspended.
    public func next(untilMS: UInt64) async throws(Failure) -> ReadResult {
        try await read(untilMS: untilMS)
    }

    private func read(untilMS: UInt64?) async throws(Failure) -> ReadResult {
        let result = await withTaskCancellationHandler {
            await executor.nextOrderedBatch(token, untilMS: untilMS)
        } onCancel: {
            Task { await executor.detachOrderedReader(token) }
        }
        return try result.get()
    }

    /// Checks continuity after a suspension. The caller still owns per-key revision checks.
    /// - Parameter batch: A previously returned batch.
    /// - Returns: Whether the attachment and its connected generation are still current.
    public func isCurrent(_ batch: Batch) async -> Bool {
        await executor.isCurrentOrderedBatch(batch, token: token)
    }

    /// Publishes one Discover using this reader's registered reply path.
    /// - Parameters:
    ///   - payload: Encoded Discover envelope for the current profile.
    ///   - timeoutMS: Positive duration up to Int32.max milliseconds.
    /// - Returns: The new round's start ordinal.
    /// - Throws: `Failure` when no round was admitted.
    public func discover(payload: [UInt8], timeoutMS: UInt32) async throws(Failure) -> UInt64 {
        try await executor.startOrderedRound(token, payload: payload, timeoutMS: timeoutMS)
    }

    /// Retires an open round early. A stale ordinal has no effect.
    /// - Parameter round: The admission ordinal returned by Discover.
    public func finish(round: UInt64) async {
        await executor.finishOrderedRound(token, ordinal: round)
    }
}

extension AxolotyRuntime {
    /// Creates a runtime with a controlled clock for host observation tests.
    /// The clock also drives presence and link repetition. Transport receipt times stay independent.
    /// - Parameters:
    ///   - definition: The finished host definition.
    ///   - transport: The transport to run.
    ///   - nowMS: A nondecreasing millisecond clock with room for future deadlines.
    ///   - sleepUntilMS: Waits until an absolute clock time or cancellation. Support concurrent waits.
    @_spi(AxolotyExperimental)
    public convenience init(
        definition: RuntimeDefinition, transport: AxolotyRuntimeTransport,
        nowMS: @escaping @Sendable () -> UInt64,
        sleepUntilMS: @escaping @Sendable (UInt64) async -> Void
    ) {
        let clock = RuntimePresenceClock(nowMS: nowMS, sleepUntilMS: sleepUntilMS)
        self.init(definition: definition, transport: transport, presence: RuntimePresenceEnvironment(clock: clock))
    }

    /// Samples all reader reservations in one executor turn, including after detach.
    /// - Returns: Logical charges excluding allocator overhead and values already handed off.
    @_spi(AxolotyExperimental)
    public func orderedReaderSnapshot() async -> RuntimeOrderedReader.Snapshot {
        await executor.orderedReaderSnapshot()
    }

    /// Atomically attaches one empty reader to an already running runtime.
    /// The caller owns discovery policy, decoding and the lifetime of the runtime.
    /// - Parameters:
    ///   - objectTypes: One to sixteen exact wire names, up to 128 UTF-8 bytes each.
    ///   - sourceID: Optional source restriction.
    ///   - objectID: Optional object restriction.
    ///   - channel: Optional exact Channel for a single reading object.
    ///   - limits: Local reservations checked before attachment.
    ///   - body: Consumes the reader until its scope ends.
    /// - Returns: The body's result.
    /// - Throws: `RuntimeOrderedReader.Failure`, cancellation or a body error.
    @_spi(AxolotyExperimental)
    public func withOrderedReader<Result: Sendable>(
        objectTypes: [String], sourceID: UUID16? = nil, objectID: UUID16? = nil,
        channel: String? = nil, limits: RuntimeOrderedReader.Limits = .init(),
        _ body: @Sendable (RuntimeOrderedReader) async throws -> Result
    ) async throws -> Result {
        try Task.checkCancellation()
        let token = try await executor.attachOrderedReader(
            types: objectTypes, source: sourceID, object: objectID, channel: channel, limits: limits
        )
        return try await withTaskCancellationHandler {
            do {
                try Task.checkCancellation()
                let result = try await body(RuntimeOrderedReader(executor: executor, token: token))
                await executor.detachOrderedReader(token)
                return result
            } catch {
                await executor.detachOrderedReader(token)
                throw error
            }
        } onCancel: { [executor] in
            Task { await executor.detachOrderedReader(token) }
        }
    }
}
