// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire

extension RuntimeReceipt {
    /// Throws unless the runtime admitted the operation.
    ///
    /// Admission does not prove transport handoff, delivery, or processing.
    ///
    /// - Throws: ``RuntimeAdmissionError`` for ``ignored`` and ``rejected(_:)``.
    public func requireAdmission() throws(RuntimeAdmissionError) {
        guard self == .accepted else { throw RuntimeAdmissionError(receipt: self) }
    }
}

/// The runtime did not admit an operation.
public struct RuntimeAdmissionError: Error, Sendable, Equatable {
    /// The receipt that refused admission: ``RuntimeReceipt/ignored`` or
    /// ``RuntimeReceipt/rejected(_:)``.
    public let receipt: RuntimeReceipt
}

/// A request without a correlation. The runtime allocates one per scope.
///
/// Pass it to ``AxolotyRuntime/first(_:accepting:deadline:isolation:)`` or
/// ``AxolotyRuntime/collect(_:limit:accepting:deadline:isolation:)``. One value
/// can be reused for any number of calls.
public struct RuntimeScopedRequest<Reply: Sendable>: Sendable {
    let capability: ProtocolCapability
    let operationName: String?
    /// Produces the payload for the transport's profile, on the caller's task.
    let encode: @Sendable (WireCodec) throws(RuntimeRequestError) -> [UInt8]
    let decode: @Sendable ([UInt8], WireCodec) -> Result<Reply, RuntimeTypedEventFailure>

    init(
        capability: ProtocolCapability,
        operationName: String?,
        encode: @escaping @Sendable (WireCodec) throws(RuntimeRequestError) -> [UInt8],
        decode: @escaping @Sendable ([UInt8], WireCodec) -> Result<Reply, RuntimeTypedEventFailure>
    ) {
        self.capability = capability
        self.operationName = operationName
        self.encode = encode
        self.decode = decode
    }

    /// The family of the replies that answer this request.
    var responseCapability: ProtocolCapability {
        switch capability {
        case .discover: return .resolve
        case .query: return .retrieve
        case .update: return .complete
        default: return .returnEvent
        }
    }
}

extension RuntimeScopedRequest where Reply == [UInt8] {
    /// A Discover request whose Resolve replies are returned unchanged.
    ///
    /// - Parameter payload: The encoded Discover payload for the transport's wire profile.
    /// - Returns: The request.
    public static func discover(payload: [UInt8]) -> Self {
        raw(.discover, payload: payload)
    }

    /// A Query request whose Retrieve replies are returned unchanged.
    ///
    /// - Parameter payload: The encoded Query payload for the transport's wire profile.
    /// - Returns: The request.
    public static func query(payload: [UInt8]) -> Self {
        raw(.query, payload: payload)
    }

    /// An Update request whose Complete replies are returned unchanged.
    ///
    /// An Update that uses two wire correlations is tracked and retired as one request.
    ///
    /// - Parameter payload: The encoded Update payload for the transport's wire profile.
    /// - Returns: The request.
    public static func update(payload: [UInt8]) -> Self {
        raw(.update, payload: payload)
    }

    /// A Call request whose Return replies are returned unchanged, including
    /// Returns that carry a remote error.
    ///
    /// - Parameters:
    ///   - operation: The operation name. An invalid name is rejected at submission.
    ///   - payload: The encoded Call payload for the transport's wire profile.
    /// - Returns: The request.
    public static func call(operation: String, payload: [UInt8]) -> Self {
        raw(.call, payload: payload, operationName: operation)
    }

    private static func raw(
        _ capability: ProtocolCapability, payload: [UInt8], operationName: String? = nil
    ) -> Self {
        Self(
            capability: capability,
            operationName: operationName,
            encode: { (_: WireCodec) throws(RuntimeRequestError) -> [UInt8] in payload },
            decode: { reply, _ in .success(reply) }
        )
    }
}

/// Why a scoped request produced no accepted successful reply.
public enum RuntimeRequestError: Error, Sendable, Equatable {
    /// The request value could not be encoded. Nothing was submitted.
    case notEncodable(reason: String)
    /// The limit is outside `1...maximum`. Nothing was submitted.
    case invalidLimit(maximum: Int)
    /// The runtime did not admit the request. Nothing was submitted.
    case notAdmitted(RuntimeAdmissionError)
    /// The deadline passed. Before submission, nothing was submitted.
    case deadlineExpired
    /// The task or the request was cancelled.
    case cancelled
    /// The transport was reset, or the runtime stopped, closed or failed.
    case disconnected
    /// The accepted reply could not be decoded or reported a remote error.
    case replyFailed(RuntimeTypedEventFailure, RuntimeEventContext)
}

/// Why a received event has no value.
public enum RuntimeTypedEventFailure: Error, Sendable, Equatable {
    /// The payload could not be decoded.
    case undecodable(reason: String)
    /// The peer reported an error.
    case remote(code: Int?, message: String?)
}

/// One received event, decoded or failed.
public struct RuntimeTypedEvent<Value: Sendable>: Sendable {
    /// Where the event came from.
    public let context: RuntimeEventContext
    /// The decoded value, or why there is none.
    public let result: Result<Value, RuntimeTypedEventFailure>

    /// Returns the decoded value.
    ///
    /// - Returns: The value in ``result``.
    /// - Throws: ``RuntimeTypedEventFailure`` when the event has no value.
    public func get() throws(RuntimeTypedEventFailure) -> Value {
        try result.get()
    }
}

/// The replies of one collection and why it ended.
public struct RuntimeCollectedReplies<Reply: Sendable>: Sendable {
    /// Accepted replies, in first-arrival order per key. The caller owns them;
    /// they are outside the runtime's retention budget.
    public let replies: [RuntimeTypedEvent<Reply>]
    /// Why the collection ended.
    public let completion: RuntimeCollectionCompletion
    /// Replies lost because the request's buffer or the hosted scope budget was full.
    public let droppedReplies: Int
}

/// Why a collection ended.
public enum RuntimeCollectionCompletion: Sendable, Equatable {
    /// The requested number of replies arrived.
    case limitReached
    /// The deadline passed.
    case deadlineExpired
    /// The task or the request was cancelled.
    case cancelled
    /// The transport was reset, or the runtime stopped, closed or failed.
    case disconnected
}

/// Whose events a scoped observation delivers.
public enum RuntimeObservationSources: Sendable, Equatable {
    /// Only events of other sources. The runtime's own events use no buffer
    /// capacity.
    case peers
    /// All events, including the runtime's own. Over MQTT the runtime receives
    /// its own Channel publication twice: once locally and once from the broker.
    case all
}

/// What a scoped observation does when its reader falls behind.
///
/// A hosted runtime also charges queued events against a budget that all scopes
/// share. Other scopes can use it up, so a buffer can lose an event, and a
/// loss-sensitive observation can overflow, before its own capacity is full.
public struct RuntimeObservationOverflow: Sendable, Equatable {
    enum Kind: Sendable, Equatable {
        case latestValue
        case lossy(capacity: Int)
        case lossSensitive(capacity: Int)
    }

    let kind: Kind

    var capacity: Int {
        switch kind {
        case .latestValue: return 1
        case .lossy(let capacity), .lossSensitive(let capacity): return capacity
        }
    }

    /// Keeps only the newest event.
    public static let latestValue = Self(kind: .latestValue)

    /// Keeps the newest events and evicts the oldest.
    ///
    /// - Parameter capacity: Buffered events, `1...` the runtime's stream capacity.
    /// - Returns: The policy.
    public static func lossy(capacity: Int) -> Self {
        Self(kind: .lossy(capacity: capacity))
    }

    /// Ends this observation, and only this one, when an event would be lost.
    ///
    /// - Parameter capacity: Buffered events, `1...` the runtime's stream capacity.
    /// - Returns: The policy.
    public static func lossSensitive(capacity: Int) -> Self {
        Self(kind: .lossSensitive(capacity: capacity))
    }
}

/// Why a scoped observation failed.
public enum RuntimeObservationError: Error, Sendable, Equatable {
    /// The observation was not attached.
    case notAdmitted(RuntimeRejection)
    /// A loss-sensitive observation lost an event, so its input is incomplete.
    case overflowed(capacity: Int)
}
