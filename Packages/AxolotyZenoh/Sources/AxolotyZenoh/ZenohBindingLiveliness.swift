// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
@_spi(AxolotyRuntimeAdapter) import Axoloty
import AxolotyWire
internal import AxolotyZenohCore
import Foundation

@_spi(AxolotyRuntimeAdapter)
extension ZenohBinding: RuntimeLivelinessReportingTransport {
    /// Stores what the token of this host says and who takes the changes.
    ///
    /// - Parameters:
    ///   - host: The start of this host.
    ///   - handler: Takes a change and returns at once.
    public func setLiveliness(
        of host: RuntimeHostStart, handler: @escaping @Sendable (RuntimeLivelinessChange) -> Void
    ) async {
        stateLock.withLock { liveliness = Liveliness(host: host, handler: handler) }
    }
}

extension ZenohBinding {
    struct Liveliness {
        let host: RuntimeHostStart
        let handler: @Sendable (RuntimeLivelinessChange) -> Void
    }

    /// The most changes that one poll takes, so that frames do not wait for long.
    static let livelinessPollLimit = 512

    /// Declares the token of this host and watches the others.
    ///
    /// Both last until the session closes. A runtime keeps its namespace, so a
    /// second activation in the same session needs nothing new.
    func declareLivelinessLocked(namespace: String) throws(AxolotyError) {
        guard let liveliness, !hasDeclaredLiveliness else { return }
        let host = liveliness.host
        let prefix = "axoloty/1-live/\(namespace)/"
        let token = prefix + "\(UUID(host.sourceID).uuidString.lowercased())/\(host.ownerEpoch)"
        try ZenohBindingSupport.requireSuccess(
            session.declareLiveliness(key: Array(token.utf8)), operation: "Zenoh liveliness declaration"
        )
        try ZenohBindingSupport.requireSuccess(
            session.watchLiveliness(key: Array((prefix + "*/*").utf8)), operation: "Zenoh liveliness subscription"
        )
        hasDeclaredLiveliness = true
    }

    func pollLivelinessLocked() {
        guard let liveliness, hasDeclaredLiveliness, !isWithoutSession else { return }
        for _ in 0..<Self.livelinessPollLimit {
            switch session.pollLiveliness() {
            case let .change(key, isAlive):
                // Not from an Axoloty host, so no lease belongs to it.
                guard let host = Self.hostStart(inLivelinessKey: key) else { continue }
                liveliness.handler(isAlive ? .appeared(host) : .disappeared(host))
            case .result(.queueFull): liveliness.handler(.unknown)
            case .result: return
            }
        }
    }

    /// Reads the last two parts of a key. The watch checked the others.
    static func hostStart(inLivelinessKey key: [UInt8]) -> RuntimeHostStart? {
        let parts = key.split(separator: UInt8(ascii: "/"), omittingEmptySubsequences: false).suffix(2)
        guard parts.count == 2, let first = parts.first, let last = parts.last,
              let sourceID = UUID16(parsing: String(decoding: first, as: UTF8.self)),
              let ownerEpoch = UInt32(String(decoding: last, as: UTF8.self)) else { return nil }
        return RuntimeHostStart(sourceID: sourceID, ownerEpoch: ownerEpoch)
    }
}
#endif
