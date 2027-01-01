// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire
import Synchronization

/// The payload limit of a runtime that carries messages above 2,048 bytes.
///
/// The runtime also bounds the payloads it holds at one time: 320 messages and
/// 128 MiB for each direction, and 128 MiB of unread events. All scoped requests
/// and observations together can hold 32 waiting values and 64 MiB. Those bounds
/// are fixed.
public struct RuntimeHostedLimits: Sendable, Equatable {
    // The larger ADR 0017 reference stays internal for qualification.
    static let reference = 64 * 1024 * 1024
    /// One full object table or receive queue, and 64 messages in progress.
    static let retainedFrames = 256 + 64
    /// Waiting values of all scoped registrations together.
    static let scopeFrames = 32
    static let qualificationReference = RuntimeHostedLimits()

    private init() {
        maximumPayloadBytes = Self.reference
        maximumRetainedFrames = Self.retainedFrames
        maximumRetainedBytes = 128 * 1024 * 1024
    }

    fileprivate init(payload: Int, frames: Int, bytes: Int) {
        maximumPayloadBytes = payload
        maximumRetainedFrames = frames
        maximumRetainedBytes = bytes
    }

    /// Largest encoded payload in bytes, including the event envelope.
    public let maximumPayloadBytes: Int
    /// Maximum simultaneously retained payload allocations per direction.
    package let maximumRetainedFrames: Int
    /// Maximum sum of retained payload lengths in bytes per direction.
    package let maximumRetainedBytes: Int

    /// Creates a payload limit without allocating storage for it.
    ///
    /// - Parameter maximumPayloadBytes: Largest encoded payload, from one byte through 8 MiB.
    /// - Throws: ``AxolotyError`` if the limit is outside its range.
    public init(maximumPayloadBytes: Int) throws(AxolotyError) {
        try self.init(maximumPayloadBytes: maximumPayloadBytes, maximumRetainedFrames: Self.retainedFrames)
    }

    /// Creates a policy with smaller retention bounds for tests.
    ///
    /// - Parameters:
    ///   - maximumPayloadBytes: Encoded frame limit, from one byte through 8 MiB.
    ///   - maximumRetainedFrames: Per-direction allocation count, from 1 through 320.
    ///     Application presence requires at least two slots to leave room for withdrawal.
    ///   - maximumRetainedBytes: Per-direction byte budget, from one full frame through 128 MiB.
    /// - Throws: ``AxolotyError`` if a limit is outside its range.
    package init(
        maximumPayloadBytes: Int, maximumRetainedFrames: Int, maximumRetainedBytes: Int = 134_217_728
    ) throws(AxolotyError) {
        guard (1...(8 * 1024 * 1024)).contains(maximumPayloadBytes),
              (1...Self.retainedFrames).contains(maximumRetainedFrames),
              (maximumPayloadBytes...134_217_728).contains(maximumRetainedBytes) else {
            throw .invalidArgument(argument: "hosted", reason: "invalid frame or retention budget")
        }
        self.maximumPayloadBytes = maximumPayloadBytes
        self.maximumRetainedFrames = maximumRetainedFrames
        self.maximumRetainedBytes = maximumRetainedBytes
    }
}

extension RuntimeHostedLimits {
    /// The budget shared by the unread events of all builder streams and of the
    /// general event stream. The capacity of each stream bounds the count.
    var eventShare: RuntimeHostedLimits {
        RuntimeHostedLimits(payload: maximumPayloadBytes, frames: .max, bytes: maximumRetainedBytes)
    }

    /// The budget shared by all scoped registrations: 32 values and half of the
    /// bytes. A smaller count for tests is halved too, and one frame always fits.
    var scopeShare: RuntimeHostedLimits {
        RuntimeHostedLimits(
            payload: maximumPayloadBytes,
            frames: max(1, min(Self.scopeFrames, maximumRetainedFrames / 2)),
            bytes: max(maximumPayloadBytes, maximumRetainedBytes / 2)
        )
    }
}

/// A snapshot of one direction's hosted payload reservations since initialization.
package struct RuntimeFrameUsage: Sendable, Equatable {
    /// Number of distinct payload allocations currently reserved.
    package internal(set) var frames = 0
    /// Sum of encoded bytes currently reserved.
    package internal(set) var bytes = 0
    /// Largest simultaneous reservation count.
    package internal(set) var peakFrames = 0
    /// Largest simultaneous reservation total in bytes.
    package internal(set) var peakBytes = 0
    /// Rejections for an oversized encoded frame or ingress route.
    package internal(set) var sizeRejections: UInt64 = 0
    /// Rejections for exceeding the retained count, including withdrawal headroom.
    package internal(set) var countRejections: UInt64 = 0
    /// Rejections for exceeding the byte budget, including withdrawal headroom.
    package internal(set) var byteRejections: UInt64 = 0
    /// Total size, count and byte rejections. A rejected reservation counts once.
    package var rejections: UInt64 { sizeRejections &+ countRejections &+ byteRejections }
}

/// Capture the failed limit while the reservation is locked. A later snapshot
/// can already reflect releases by a handler or transport callback.
enum RuntimeRetentionRejection: Error {
    case size(Int)
    case frames(Int)
    case bytes(Int)

    var capacity: Int {
        switch self {
        case .size(let limit), .frames(let limit), .bytes(let limit): limit
        }
    }

    var detail: String {
        switch self {
        case .size: "frame exceeds configured payload capacity"
        case .frames: "retained frame count limit reached"
        case .bytes: "retained byte budget exhausted"
        }
    }
}

/// One atomic admission point per direction, also callable on a transport thread.
final class RuntimeFrameBudget: Sendable {
    let limits: RuntimeHostedLimits
    private let usage = Mutex(RuntimeFrameUsage())

    init(_ limits: RuntimeHostedLimits) { self.limits = limits }

    var snapshot: RuntimeFrameUsage { usage.withLock { $0 } }

    /// Whether `count` bytes would fit once the given reservations are gone.
    func admits(_ count: Int, afterReleasing frames: Int, bytes: Int) -> Bool {
        usage.withLock {
            count <= limits.maximumPayloadBytes
                && $0.frames - frames < limits.maximumRetainedFrames
                && count <= limits.maximumRetainedBytes - ($0.bytes - bytes)
        }
    }

    /// Whether frames of these sizes fit together now.
    func admits(_ counts: [Int]) -> Bool {
        usage.withLock { state in
            counts.allSatisfy { $0 <= limits.maximumPayloadBytes }
                && counts.count <= limits.maximumRetainedFrames - state.frames
                && counts.reduce(0, +) <= limits.maximumRetainedBytes - state.bytes
        }
    }

    /// How many frames of the largest size surely fit now.
    var room: Int {
        usage.withLock {
            min(
                limits.maximumRetainedFrames - $0.frames,
                (limits.maximumRetainedBytes - $0.bytes) / limits.maximumPayloadBytes
            )
        }
    }

    /// Includes frames rejected at a route or payload boundary before any reservation.
    func recordOversize() {
        usage.withLock { $0.sizeRejections &+= 1 }
    }

    /// Application presence declarations must leave room for one withdrawal
    /// after transient sends drain. Charge only the first failing limit.
    func reserve(
        _ count: Int, declarations: (frames: Int, bytes: Int)? = nil
    ) throws(RuntimeRetentionRejection) -> RuntimeFrameLease {
        try usage.withLock { state throws(RuntimeRetentionRejection) in
            guard count >= 0, count <= limits.maximumPayloadBytes else {
                state.sizeRejections &+= 1
                throw .size(limits.maximumPayloadBytes)
            }
            let leavesFrame = declarations.map { $0.frames + 1 < limits.maximumRetainedFrames } ?? true
            guard state.frames < limits.maximumRetainedFrames, leavesFrame else {
                state.countRejections &+= 1
                throw .frames(limits.maximumRetainedFrames)
            }
            let leavesBytes = declarations.map {
                count <= limits.maximumRetainedBytes - $0.bytes - min(128, limits.maximumPayloadBytes)
            } ?? true
            guard count <= limits.maximumRetainedBytes - state.bytes, leavesBytes else {
                state.byteRejections &+= 1
                throw .bytes(limits.maximumRetainedBytes)
            }
            state.frames += 1
            state.bytes += count
            state.peakFrames = max(state.peakFrames, state.frames)
            state.peakBytes = max(state.peakBytes, state.bytes)
            return RuntimeFrameLease(budget: self, count: count)
        }
    }

    fileprivate func release(_ count: Int) {
        usage.withLock {
            $0.frames -= 1
            $0.bytes -= count
        }
    }
}

/// Follows one immutable allocation without relevant spare capacity through all runtime holds.
/// Application and transport owners never receive the reservation itself.
final class RuntimeFrameLease: Sendable {
    private let budget: RuntimeFrameBudget
    let count: Int

    fileprivate init(budget: RuntimeFrameBudget, count: Int) {
        self.budget = budget
        self.count = count
    }

    deinit { budget.release(count) }
}

struct RuntimeHeld<Value: Sendable>: Sendable {
    let value: Value
    let lease: RuntimeFrameLease?
    /// The additional charge against the scope budget, if a scope holds this.
    var scopeLease: RuntimeFrameLease?
}

extension [UInt8] {
    /// These bytes without memory that no reservation accounts for.
    ///
    /// A caller can hand us a short Array with arbitrarily large spare capacity.
    /// Then this copies the initialized prefix only. A copy has spare capacity
    /// too, because the allocator rounds sizes up: by up to 16 bytes, or by a page
    /// for a large block on Linux. An Array with no more than that is shared.
    var withoutExcessCapacity: [UInt8] {
        guard capacity - count > Swift.max(16, count / 32) else { return self }
        return withUnsafeBufferPointer { [UInt8]($0) }
    }
}

extension RuntimeOperation {
    /// Holds the payload after acquiring its reservation.
    func retained(in budget: RuntimeFrameBudget?) throws(RuntimeRetentionRejection) -> RuntimeHeld<Self> {
        guard let budget else { return RuntimeHeld(value: self, lease: nil) }
        let lease = try budget.reserve(payload.count)
        let owned = Self(
            capability: capability, sourceID: sourceID, correlationID: correlationID,
            payload: payload.withoutExcessCapacity,
            requestTimeoutMS: requestTimeoutMS, operationName: operationName
        )
        return RuntimeHeld(value: owned, lease: lease)
    }
}

enum RuntimeIngress: Sendable {
    case frame(RuntimeHeld<RuntimeInboundFrame>)
    case oversized

    init(
        _ frame: RuntimeInboundFrame, budget: RuntimeFrameBudget?, maximumRouteBytes: Int,
        maximumPayloadBytes: Int? = nil
    ) throws(RuntimeRetentionRejection) {
        let owned: RuntimeInboundFrame
        let lease: RuntimeFrameLease
        switch frame {
        case .profile(let route, let bytes, let now), .externalIo(let route, let bytes, let now):
            if let limit = budget?.limits.maximumPayloadBytes ?? maximumPayloadBytes,
               route.utf8.count > maximumRouteBytes || bytes.count > limit {
                budget?.recordOversize()
                self = .oversized
                return
            }
            guard let budget else {
                self = .frame(RuntimeHeld(value: frame, lease: nil))
                return
            }
            lease = try budget.reserve(bytes.count)
            let payload = bytes.withoutExcessCapacity
            if case .profile = frame {
                owned = .profile(route: route, payload: payload, nowMS: now)
            } else {
                owned = .externalIo(route: route, payload: payload, nowMS: now)
            }
        }
        self = .frame(RuntimeHeld(value: owned, lease: lease))
    }
}

extension BorrowedProtocolAction {
    /// The processor borrows the complete input payload for every action in
    /// the batch. Materialize route metadata once per action, sharing the
    /// admitted array across delivery, publication and association fan-out.
    func owned(sharing payload: [UInt8]) -> OwnedProtocolAction {
        switch self {
        case .deliver(let delivery):
            return .deliver(delivery.owned(sharing: payload))
        case .associationChanged(let change):
            return .associationChanged(OwnedIoAssociationTransition(
                delivery: change.delivery.owned(sharing: payload),
                sourceID: change.sourceID, actorID: change.actorID, change: change.change,
                route: change.route?.owned(), routeClassification: change.routeClassification
            ))
        case .publish(let publication):
            return .publish(OwnedProtocolPublication(
                routingKey: publication.routingKey, target: publication.ownedTarget(),
                payload: payload, isApplicationDelivery: publication.isApplicationDelivery
            ))
        case .externalRouteActivated, .externalRouteDeactivated:
            return owned()
        }
    }
}

private extension BorrowedProtocolDelivery {
    func owned(sharing payload: [UInt8]) -> OwnedProtocolDelivery {
        let metadata = BorrowedProtocolDelivery(
            routingKey: routingKey, deliveryKey: deliveryKey, routeClassification: routeClassification,
            topic: topic, payload: .empty
        ).owned()
        return OwnedProtocolDelivery(
            routingKey: routingKey, deliveryKey: metadata.deliveryKey, routeClassification: routeClassification,
            topic: metadata.topic, payload: payload
        )
    }
}
