// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire
import ErrorKit
import Foundation

extension OwnedProtocolAction {
    var capability: ProtocolCapability {
        switch self {
        case .deliver(let value): return value.routingKey.capability
        case .publish(let value): return value.routingKey.capability
        case .associationChanged(let value): return value.delivery.routingKey.capability
        case .externalRouteActivated, .externalRouteDeactivated: return .associate
        }
    }

    var isPublication: Bool {
        if case .publish = self { return true }
        return false
    }
}

/// A single synchronous processor call borrows these slots. A withdrawal or
/// owner change can emit one trigger, one removal and one unsubscribe per row.
/// Only unsubscribes need additional space in the outbound pump.
struct RuntimeActionSink: ProtocolActionSink {
    static let releaseCapacity = ProtocolBufferConfig.Preset.hostDefault
    private static let actionCapacity = 1 + 2 * releaseCapacity
    private var actions = ReusableProtocolActionSink(capacity: actionCapacity)
    private var remainingReleases: Int?

    private(set) var releaseBlocked = false
    var rejectedActionCount: Int? { actions.rejectedActionCount }
    var isReleaseBatch: Bool { remainingReleases != nil }
    var count: Int { actions.count }
    var remainingCapacity: Int { actions.remainingCapacity }
    var maximumPayloadBytes: Int { actions.maximumPayloadBytes }
    subscript(index: Int) -> BorrowedProtocolAction? { actions[index] }

    mutating func prepare(maximumActionCount: Int, releaseCapacity: Int? = nil) {
        releaseBlocked = false
        remainingReleases = releaseCapacity
        actions.prepare(maximumActionCount: isReleaseBatch ? Self.actionCapacity : maximumActionCount)
    }

    mutating func preflight(actionCount: Int) -> Bool {
        actions.preflight(actionCount: actionCount)
    }

    mutating func append(_ action: BorrowedProtocolAction) -> Bool {
        // The processor preflights the combined action count. Only the actual
        // transitions tell us how many rows held a transport reference. Roll
        // back the entire borrow on overflow, before the processor commits.
        if case .externalRouteDeactivated = action, let available = remainingReleases {
            guard available > 0 else {
                removeAll()
                releaseBlocked = true
                return false
            }
            remainingReleases = available - 1
        }
        return actions.append(action)
    }

    mutating func removeAll() {
        actions.removeAll()
        remainingReleases = nil
    }
}

struct TransportRouteClassifier: ProtocolRouteClassifier {
    let transport: any AxolotyRuntimeTransport

    func classify(_ route: ByteSlice) -> ProtocolRouteClassification {
        transport.classifyRoute(route)
    }
}

func runtimeErrorDetail(_ error: Error) -> String {
    let wrapped = error as? AxolotyError ?? AxolotyError.caught(error)
    return ErrorKit.errorChainDescription(for: wrapped)
}

func monotonicNowMS() -> UInt32 {
    UInt32(truncatingIfNeeded: monotonicUptimeMS())
}

func monotonicUptimeMS() -> UInt64 {
    DispatchTime.now().uptimeNanoseconds / 1_000_000
}

extension OwnedWireEvent {
    /// Encodes this event into a new, exactly sized byte array.
    ///
    /// Package-visible so first-party runtime modules share one owned-event
    /// encoder without this becoming public API.
    ///
    /// - Parameter capacity: The largest encoding accepted, in bytes.
    /// - Returns: The encoded payload for this event's wire profile.
    /// - Throws: ``WireEncodeError/bufferOverflow`` if the encoding exceeds `capacity`.
    package func encodedBytes(
        capacity: Int = WireBufferConfig.maxPayloadSize
    ) throws(WireEncodeError) -> [UInt8] {
        try runtimeEncodedBytes(profile: profile, capacity: capacity) { writer throws(WireEncodeError) in
            try encode(to: &writer)
        }
    }
}

/// The body must be repeatable. Only buffer exhaustion retries. At most one
/// scratch array and the successful, right-sized result coexist. Never retain
/// an Array whose spare capacity is proportional to the configured ceiling.
func runtimeEncodedBytes(
    profile: WireProfile,
    capacity: Int,
    _ body: (inout WireWriter) throws(WireEncodeError) -> Void
) throws(WireEncodeError) -> [UInt8] {
    guard capacity > 0 else { throw .bufferOverflow }
    let codec = WireCodec(profile: profile, maximumPayloadBytes: capacity)
    var size = min(128, capacity)
    while true {
        var scratch = [UInt8](repeating: 0, count: size)
        let result = scratch.withUnsafeMutableBufferPointer { buffer -> Result<Int, WireEncodeError> in
            guard let base = buffer.baseAddress else { return .failure(.bufferOverflow) }
            var writer = codec.writer(buffer: base, capacity: buffer.count)
            do throws(WireEncodeError) {
                try body(&writer)
                return .success(writer.position)
            } catch {
                return .failure(error)
            }
        }
        switch result {
        case .success(let length):
            return length == size ? scratch : scratch.withUnsafeBufferPointer { Array($0.prefix(length)) }
        case .failure(.bufferOverflow) where size < capacity:
            size += min(size, capacity - size)
        case .failure(let error):
            throw error
        }
    }
}

extension ByteSlice {
    /// Package-visible so the transport adapter can compare a borrowed route
    /// against a literal without this becoming public API.
    package func utf8Equals(_ value: String) -> Bool {
        guard value.utf8.count == length else { return false }
        var index = 0
        for expected in value.utf8 {
            guard byte(at: index) == expected else { return false }
            index += 1
        }
        return true
    }
}
