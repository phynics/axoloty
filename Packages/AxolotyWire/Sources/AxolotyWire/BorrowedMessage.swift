// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

/// A borrowed view of an incoming MQTT PUBLISH, zero-allocation.
///
/// Replaces the `RawMQTTMessage` (topic String + payload [UInt8]) and
/// `ParsedMQTTMessage` (topic fields as Strings + payload String) with a
/// single borrowed view that holds raw pointers into the receive buffer.
///
/// The routing decision is made from `eventType` (a 3-byte comparison via
/// `TopicView`) without ever allocating a `String` via
/// `String.components(separatedBy:)`. The payload is accessed via
/// `WireReader` for typed field decode without a JSON value tree.
///
/// - Important: Use this type and every value derived from it only while the
///   topic and payload buffers are pinned. Do not capture it in an escaping
///   closure, cross an `await`, create a `Task`, hop to an actor or another
///   isolation domain, or yield it to an `AsyncStream`. Copy the needed fields
///   first. This type is intentionally not `Sendable`; it is designed for
///   synchronous dispatch in the routing hot path.
///
/// Embedded routing consumes this view synchronously. A host adapter must make
/// owned values before asynchronous delivery: copy payload bytes into `[UInt8]`
/// and materialize topic metadata into `String` values before yielding an
/// `AsyncStream` closure, creating a task, or sending into an actor.
public struct BorrowedMessage: ~Sendable {
    private var maximumPayloadBytes = WireBufferConfig.maxPayloadSize

    /// The parsed topic view borrowing the topic bytes.
    public let topic: TopicView
    /// The message payload as a borrowed byte slice.
    public let payload: ByteSlice
    /// The Coaty event type parsed from the topic, or nil for raw topics.
    public let eventType: WireEventType?

    /// Creates a borrowed message from raw topic and payload bytes.
    ///
    /// - Important: This initializer performs **no size validation**. It is
    ///   intended for callers that have already bounded the input (e.g. a
    ///   fixed-size receive buffer). For untrusted input, use
    ///   ``validated(topicBytes:topicLength:payloadBytes:payloadLength:)``,
    ///   which enforces ``WireBufferConfig.maxTopicLength`` and
    ///   ``WireBufferConfig.maxPayloadSize`` and throws a structured
    ///   ``WireDecodeError`` on overflow.
    public init(
        topicBytes: UnsafePointer<UInt8>,
        topicLength: Int,
        payloadBytes: UnsafePointer<UInt8>,
        payloadLength: Int
    ) {
        self.topic = TopicView(topicBytes: topicBytes, length: topicLength)
        self.payload = ByteSlice(bytes: payloadBytes, length: payloadLength)
        self.eventType = self.topic.eventType
    }

    /// Creates a borrowed message from raw topic and payload bytes, enforcing
    /// the bounded-cost limits in ``WireBufferConfig``.
    ///
    /// Use this factory for untrusted input (e.g. an MQTT PUBLISH from a
    /// peer). It checks that the topic and payload lengths are nonnegative and
    /// no greater than ``WireBufferConfig.maxTopicLength`` and
    /// ``WireBufferConfig.maxPayloadSize`` before constructing the view, so an
    /// oversized message is rejected with a structured ``WireDecodeError``
    /// rather than driving unbounded allocation or processing on a
    /// memory-constrained device.
    ///
    /// - Parameters:
    ///   - topicBytes: A pointer to the UTF-8 topic bytes.
    ///   - topicLength: The number of valid topic bytes.
    ///   - payloadBytes: A pointer to the payload bytes.
    ///   - payloadLength: The number of valid payload bytes.
    /// - Throws: ``WireDecodeError`` with reason
    ///   ``.malformedTopic`` if `topicLength` is negative,
    ///   ``.unexpectedEndOfInput`` if `payloadLength` is negative,
    ///   ``.topicExceedsLimit`` if `topicLength` exceeds
    ///   ``WireBufferConfig.maxTopicLength``, or ``.payloadExceedsLimit`` if
    ///   `payloadLength` exceeds ``WireBufferConfig.maxPayloadSize``.
    public static func validated(
        topicBytes: UnsafePointer<UInt8>,
        topicLength: Int,
        payloadBytes: UnsafePointer<UInt8>,
        payloadLength: Int
    ) throws(WireDecodeError) -> BorrowedMessage {
        try validated(topicBytes: topicBytes, topicLength: topicLength, payloadBytes: payloadBytes,
                      payloadLength: payloadLength, maximumPayloadBytes: WireBufferConfig.maxPayloadSize)
    }

    /// Validates a borrowed message with a configured frame bound.
    ///
    /// - Parameters:
    ///   - topicBytes: Borrowed topic bytes.
    ///   - topicLength: Topic length, at most 256 bytes.
    ///   - payloadBytes: Borrowed encoded frame.
    ///   - payloadLength: Number of valid frame bytes.
    ///   - maximumPayloadBytes: Frame bound used for validation and decoding.
    /// - Returns: A message borrowing both inputs.
    /// - Throws: ``WireDecodeError`` on negative or oversized lengths.
    public static func validated(
        topicBytes: UnsafePointer<UInt8>, topicLength: Int,
        payloadBytes: UnsafePointer<UInt8>, payloadLength: Int, maximumPayloadBytes: Int
    ) throws(WireDecodeError) -> BorrowedMessage {
        if topicLength < 0 {
            throw WireDecodeError(.malformedTopic)
        }
        if payloadLength < 0 {
            throw WireDecodeError(.unexpectedEndOfInput)
        }
        if topicLength > WireBufferConfig.maxTopicLength {
            throw WireDecodeError(.topicExceedsLimit, byteOffset: topicLength)
        }
        if payloadLength > maximumPayloadBytes {
            throw WireDecodeError(.payloadExceedsLimit, byteOffset: payloadLength)
        }
        var message = BorrowedMessage(
            topicBytes: topicBytes, topicLength: topicLength,
            payloadBytes: payloadBytes, payloadLength: payloadLength
        )
        message.maximumPayloadBytes = maximumPayloadBytes
        return message
    }

    /// Validates borrowed MQTT bytes and passes their view to a synchronous body.
    ///
    /// Prefer this scoped factory at transport boundaries where the topic and
    /// payload buffers are pinned only for the duration of a callback. The
    /// `BorrowedMessage` and any ``ByteSlice``, ``TopicView``, or ``WireReader``
    /// derived from it are valid only while `body` executes. Copy data needed
    /// after the callback returns, before an `await`, or before sending it to
    /// another isolation domain.
    ///
    /// - Parameters:
    ///   - topicBytes: A pointer to the UTF-8 topic bytes.
    ///   - topicLength: The number of valid topic bytes.
    ///   - payloadBytes: A pointer to the payload bytes.
    ///   - payloadLength: The number of valid payload bytes.
    ///   - body: A synchronous operation using the validated borrowed message.
    /// - Returns: The result returned by `body`.
    /// - Throws: ``WireDecodeError`` for an oversized topic or payload, or a
    ///   ``WireDecodeError`` thrown by `body`.
    public static func withValidated<R>(
        topicBytes: UnsafePointer<UInt8>,
        topicLength: Int,
        payloadBytes: UnsafePointer<UInt8>,
        payloadLength: Int,
        _ body: (BorrowedMessage) throws(WireDecodeError) -> R
    ) throws(WireDecodeError) -> R {
        try body(validated(
            topicBytes: topicBytes,
            topicLength: topicLength,
            payloadBytes: payloadBytes,
            payloadLength: payloadLength
        ))
    }

    private var codec: WireCodec {
        WireCodec(profile: profile ?? .coaty3JSON, maximumPayloadBytes: maximumPayloadBytes)
    }

    /// Creates a WireReader for the payload, enabling typed field access
    /// without allocating a String or intermediate JSON tree.
    ///
    /// The reader's engine follows the route profile: `coaty/3` reads JSON and
    /// `axoloty/1` reads deterministic CBOR. A raw (non-Coaty) topic keeps the
    /// JSON engine.
    ///
    /// - Important: This method is available in every build. In a build
    ///   without `_JSONCore`, an `axoloty/1` route produces a CBOR reader.
    ///   Other routes produce a reader whose validation throws
    ///   `WireDecodeError(.invalidValue)`, matching ``WireCodec/reader(bytes:length:)``.
    public func reader() -> WireReader {
        return payload.withBytes { ptr, len in
            codec.reader(
                bytes: UnsafeRawPointer(ptr).assumingMemoryBound(to: UInt8.self),
                length: len
            )
        }
    }

    /// Creates a reader with caller-owned tokenizer scratch storage.
    ///
    /// The returned reader still borrows this message's payload; the
    /// workspace is used only during construction and is not retained. The
    /// workspace is used for the `coaty/3` JSON engine; an `axoloty/1` route
    /// selects the CBOR engine, which needs no workspace.
    ///
    /// - Important: In a build without `_JSONCore`, the `coaty/3` JSON arm is
    ///   unavailable, so every route is served by ``reader()``; an `axoloty/1`
    ///   route reads CBOR and other routes report the validation error above.
    public func reader<Workspace: WireParserWorkspace & ~Copyable>(
        workspace: inout Workspace
    ) -> WireReader {
        payload.withBytes { pointer, length in
            codec.reader(bytes: pointer.assumingMemoryBound(to: UInt8.self), length: length, workspace: &workspace)
        }
    }

    /// The wire profile selected by the route prefix, or nil for a raw topic.
    public var profile: WireProfile? {
        topic.profile
    }

    /// Decodes and owns this message's event in the route profile.
    ///
    /// The owned event retains the raw field bytes in the profile that
    /// produced them. It is the correct ownership step for asynchronous
    /// delivery: it validates and copies every borrowed field before the
    /// pinned buffers are released.
    ///
    /// - Throws: ``WireDecodeError`` if the topic is not a Coaty event or a
    ///   raw field is malformed or not a legal value of the route profile.
    ///
    /// - Important: This method is available in every build. In a build
    ///   without `_JSONCore`, an `axoloty/1` route owns CBOR fields and a
    ///   JSON route throws `WireDecodeError(.invalidValue)`. A raw or
    ///   unrecognized route throws `WireDecodeError(.malformedTopic)`.
    public func ownedEvent() throws(WireDecodeError) -> OwnedWireEvent {
        try BorrowedWireEvent(message: self).owned(codec: codec)
    }

    /// Whether this message is a raw (non-Coaty) topic.
    public var isRawTopic: Bool {
        topic.isRawTopic
    }
}
