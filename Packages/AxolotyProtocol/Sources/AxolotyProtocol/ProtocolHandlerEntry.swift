// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyWire

/// A thin handler receiving caller context and borrowed wire buffers.
public typealias ProtocolHandlerFunction = @convention(thin) (
    UInt32,
    UnsafePointer<UInt8>?, Int,
    UnsafePointer<UInt8>?, Int
) -> Void

/// A noncapturing callback entry owned by the caller of a subscription registry.
public struct ProtocolHandlerEntry {
    /// The thin callback receives the numeric context and borrowed buffers.
    public let function: ProtocolHandlerFunction
    /// Caller-owned context identity. The registry never owns the referenced object.
    public var context: UInt32
    /// Generation used to reject stale registrations.
    public var generation: UInt32
    /// Whether dispatch is currently permitted.
    public var active: Bool

    /// Creates a noncapturing handler entry.
    ///
    /// - Parameters:
    ///   - function: Thin callback invoked with `context` and borrowed buffers.
    ///   - context: Caller-owned numeric context handle.
    ///   - generation: Initial generation supplied by the caller.
    ///   - active: Whether the entry may be registered.
    public init(
        function: @escaping ProtocolHandlerFunction,
        context: UInt32,
        generation: UInt32 = 1,
        active: Bool = true
    ) {
        self.function = function
        self.context = context
        self.generation = generation
        self.active = active
    }

    /// Invokes the entry with borrowed normalized buffers.
    @inline(__always)
    func invoke(topic: ByteSlice?, payload: ByteSlice) {
        if let topic {
            topic.withBytes { topicBytes, topicLength in
                payload.withBytes { payloadBytes, payloadLength in
                    function(
                        context,
                        topicBytes.assumingMemoryBound(to: UInt8.self), topicLength,
                        payloadBytes.assumingMemoryBound(to: UInt8.self), payloadLength
                    )
                }
            }
        } else {
            payload.withBytes { payloadBytes, payloadLength in
                function(
                    context, nil, 0,
                    payloadBytes.assumingMemoryBound(to: UInt8.self), payloadLength
                )
            }
        }
    }
}
