// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

// Entry points that `check-embedded-stack.mjs` measures. The caller owns the
// runtime storage, so the storage itself is not part of a measured frame.

import AxolotyProtocol
import AxolotyStaticRuntime
import AxolotyWire

typealias StackProbeRuntime = StaticRuntime<2, 512>

@_cdecl("axoloty_stack_probe_receive")
public func stackProbeReceive(
    _ runtime: UnsafeMutableRawPointer,
    _ topic: UnsafePointer<UInt8>, _ topicLength: Int,
    _ payload: UnsafePointer<UInt8>, _ payloadLength: Int
) -> Bool {
    runtime.assumingMemoryBound(to: StackProbeRuntime.self).pointee.receive(
        topic: ByteSlice(bytes: topic, length: topicLength),
        payload: ByteSlice(bytes: payload, length: payloadLength),
        nowMS: 1
    ) == .accepted
}

@_cdecl("axoloty_stack_probe_send")
public func stackProbeSend(
    _ runtime: UnsafeMutableRawPointer,
    _ payload: UnsafePointer<UInt8>, _ payloadLength: Int
) -> Bool {
    guard let operation = try? ProtocolLocalOperation(
        capability: .associate,
        sourceID: .zero,
        payload: ByteSlice(bytes: payload, length: payloadLength)
    ) else { return false }
    return runtime.assumingMemoryBound(to: StackProbeRuntime.self).pointee.send(operation) == .accepted
}

@_cdecl("axoloty_stack_probe_drain")
public func stackProbeDrain(_ runtime: UnsafeMutableRawPointer) -> Int {
    var bytes = 0
    runtime.assumingMemoryBound(to: StackProbeRuntime.self).pointee.drain { action in
        if case .publish(let publication) = action { bytes += publication.payload.length }
    }
    return bytes
}
