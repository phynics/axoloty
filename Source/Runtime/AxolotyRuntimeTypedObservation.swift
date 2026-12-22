// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire

/// The parts of one typed Channel event.
public struct RuntimeChannelValue<Object: Sendable, PrivateData: Sendable>: Sendable {
    /// The published object.
    public let object: Object
    /// The private data, or `nil` when the event carries none or the contract
    /// has no private data codec.
    public let privateData: PrivateData?
}

/// A scoped stream of events decoded by a contract.
///
/// Each event is decoded when it is read, on the reader's task. An event that
/// cannot be decoded is delivered with a failure and the stream continues. One
/// reader may consume the stream, inside the `observe` body that provides it.
public struct RuntimeTypedEventStream<Value: Sendable>: AsyncSequence, Sendable {
    /// The value yielded by this stream.
    public typealias Element = RuntimeTypedEvent<Value>

    /// The iterator of a ``RuntimeTypedEventStream``.
    public struct AsyncIterator: AsyncIteratorProtocol {
        private var base: RuntimeEventStream.AsyncIterator
        private let wire: WireCodec
        private let decode: @Sendable ([UInt8], WireCodec) -> Result<Value, RuntimeTypedEventFailure>

        fileprivate init(
            base: RuntimeEventStream.AsyncIterator,
            wire: WireCodec,
            decode: @escaping @Sendable ([UInt8], WireCodec) -> Result<Value, RuntimeTypedEventFailure>
        ) {
            self.base = base
            self.wire = wire
            self.decode = decode
        }

        /// Waits for the next event and decodes it.
        ///
        /// - Parameter actor: The reader's isolation.
        /// - Returns: The next event, or `nil` when the stream has ended.
        public mutating func next(isolation actor: isolated (any Actor)?) async -> RuntimeTypedEvent<Value>? {
            guard let event = await base.next(isolation: actor) else { return nil }
            return RuntimeTypedEvent(context: event.context, result: decode(event.value, wire))
        }

        /// Waits for the next event and decodes it.
        ///
        /// - Returns: The next event, or `nil` when the stream has ended.
        public mutating func next() async -> RuntimeTypedEvent<Value>? {
            await next(isolation: nil)
        }
    }

    let base: RuntimeEventStream
    let wire: WireCodec
    let decode: @Sendable ([UInt8], WireCodec) -> Result<Value, RuntimeTypedEventFailure>

    /// Creates an iterator over decoded events.
    ///
    /// - Returns: The iterator.
    public func makeAsyncIterator() -> AsyncIterator {
        AsyncIterator(base: base.makeAsyncIterator(), wire: wire, decode: decode)
    }
}

extension AxolotyRuntime {
    /// Observes Advertise events of one object type for the duration of `body`.
    ///
    /// Each publication arrives once, and no other `objectType` arrives. An
    /// object the codec refuses is delivered as
    /// ``RuntimeTypedEventFailure/undecodable(reason:)``. The runtime's own
    /// advertisements of this type are delivered too; the context's
    /// ``RuntimeEventContext/provenance`` tells them apart.
    ///
    /// The protocol processor admits an object a source has already advertised
    /// according to its profile and presence policy, so `axoloty/1` does not
    /// deliver a repeated Advertise of one object.
    ///
    /// Attachment, overflow, detach and reconnect behave as for the raw
    /// ``observe(_:overflow:isolation:_:)``.
    ///
    /// - Parameters:
    ///   - contract: The object family.
    ///   - overflow: What happens when `body` falls behind.
    ///   - isolation: The caller's isolation.
    ///   - body: Reads the stream. The stream is finished when `body` returns.
    /// - Returns: The value `body` returns.
    /// - Throws: ``RuntimeObservationError``, `CancellationError` when the task
    ///   was already cancelled, or the error from `body`.
    public func observe<Object, Output>(
        _ contract: RuntimeObjectContract<Object>,
        overflow: RuntimeObservationOverflow,
        isolation: isolated (any Actor)? = #isolation,
        _ body: (RuntimeTypedEventStream<Object>) async throws -> Output
    ) async throws -> Output {
        let codec = contract.object
        let objectType = contract.objectType
        let wire = executor.contractCodec
        return try await observe(
            .advertise(objectType: objectType), overflow: overflow, isolation: isolation
        ) { events in
            try await body(RuntimeTypedEventStream(base: events, wire: wire) { payload, wire in
                RuntimeContractWire.eventObject(payload, using: codec, objectType: objectType, wire: wire)
            })
        }
    }

    /// Observes the events of one typed Channel for the duration of `body`.
    ///
    /// A Channel event with several `objects`, or with private data and no
    /// object, is delivered as
    /// ``RuntimeTypedEventFailure/undecodable(reason:)``, as is one a codec
    /// refuses. A contract without private data ignores any the event carries.
    ///
    /// Attachment, overflow, detach and reconnect behave as for the raw
    /// ``observe(_:overflow:isolation:_:)``.
    ///
    /// - Parameters:
    ///   - contract: The Channel.
    ///   - overflow: What happens when `body` falls behind.
    ///   - isolation: The caller's isolation.
    ///   - body: Reads the stream. The stream is finished when `body` returns.
    /// - Returns: The value `body` returns.
    /// - Throws: ``RuntimeObservationError``, `CancellationError` when the task
    ///   was already cancelled, or the error from `body`.
    public func observe<Object, PrivateData, Output>(
        _ contract: RuntimeChannelContract<Object, PrivateData>,
        overflow: RuntimeObservationOverflow,
        isolation: isolated (any Actor)? = #isolation,
        _ body: (RuntimeTypedEventStream<RuntimeChannelValue<Object, PrivateData>>) async throws -> Output
    ) async throws -> Output {
        let objectCodec = contract.object
        let privateCodec = contract.privateData
        let wire = executor.contractCodec
        return try await observe(
            .channel(identifier: contract.identifier), overflow: overflow, isolation: isolation
        ) { events in
            try await body(RuntimeTypedEventStream(base: events, wire: wire) { payload, wire in
                RuntimeContractWire.channelValue(payload, using: objectCodec, privateData: privateCodec, wire: wire)
            })
        }
    }
}
