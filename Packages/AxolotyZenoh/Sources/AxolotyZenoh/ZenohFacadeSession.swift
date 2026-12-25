// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import Axoloty
import AxolotyWire
import AxolotyZenohCore

struct ExternalSubscription {
    let route: [UInt8]
    var subscription: Int
    var referenceCount: Int
}

protocol ZenohBindingSession: AnyObject {
    func open(configuration: ZenohBindingConfiguration) -> ZenohResult
    func close() -> ZenohResult
    func publish(route: [UInt8], payload: [UInt8]) -> ZenohResult
    func subscribe(route: [UInt8]) throws(AxolotyError) -> Int
    func unsubscribe(_ subscription: Int) -> ZenohResult
    func poll(_ subscription: Int, into storage: inout ZenohFrameStorage) -> ZenohPollResult
    func connectedRouterCount() -> ZenohRouterCountResult
    /// The number of router connections lost since `open`.
    func lostRouterCount() -> UInt32
    /// The connections to other hosts, or `nil` if they cannot be read now.
    func linkStatus() -> ZenohLinkStatus?
    func memoryStats() -> ZenohSessionMemoryStats?
    /// Declares that this host is alive, until `close`.
    func declareLiveliness(key: [UInt8]) -> ZenohResult
    /// Watches which hosts are alive, until `close`.
    func watchLiveliness(key: [UInt8]) -> ZenohResult
    func pollLiveliness() -> ZenohLivelinessPollResult
}

extension ZenohBindingSession {
    func lostRouterCount() -> UInt32 { 0 }
    func linkStatus() -> ZenohLinkStatus? { nil }
    func memoryStats() -> ZenohSessionMemoryStats? { nil }
    func declareLiveliness(key: [UInt8]) -> ZenohResult { .success }
    func watchLiveliness(key: [UInt8]) -> ZenohResult { .success }
    func pollLiveliness() -> ZenohLivelinessPollResult { .result(.queueEmpty) }
}

extension ZenohBindingMode {
    /// The façade connectivity mode that matches this host binding mode.
    var coreMode: ZenohMode {
        switch self {
        case .client: return .client
        case .peer: return .peer
        case .router: return .router
        }
    }
}

/// Couples the move-only Swift session with its opaque façade handles.
///
/// Each binding serializes the calls to this owner, but polls and counts routers
/// while `publish` runs. `publish` must therefore not change this owner or read
/// `subscriptions`.
final class ZenohFacadeSession: ZenohBindingSession {
    private var session = ZenohSession()
    private var subscriptions: [(id: Int, handle: ZenohSubscription)] = []
    private var nextSubscriptionID = 0

    func open(configuration: ZenohBindingConfiguration) -> ZenohResult {
        withSlice(Array((configuration.connectEndpoints.first ?? "").utf8)) { endpointSlice in
            var settings = ZenohConfiguration(
                mode: configuration.mode.coreMode,
                connectEndpoint: endpointSlice.length == 0 ? nil : endpointSlice,
                multicastScoutingEnabled: configuration.multicastScoutingEnabled,
                gossipScoutingEnabled: configuration.gossipScoutingEnabled,
                maximumPayloadBytes: configuration.maximumPayloadBytes
            )
            settings.furtherConnectEndpoints = Array(configuration.connectEndpoints.dropFirst())
            settings.listenEndpoints = configuration.listenEndpoints
            settings.certificates = configuration.security?.coreCertificates
            return session.open(configuration: settings)
        }
    }

    func close() -> ZenohResult {
        subscriptions.removeAll(keepingCapacity: true)
        return session.close()
    }

    func publish(route: [UInt8], payload: [UInt8]) -> ZenohResult {
        withSlice(route) { routeSlice in
            withSlice(payload) { payloadSlice in
                session.publish(key: routeSlice, payload: payloadSlice)
            }
        }
    }

    func subscribe(route: [UInt8]) throws(AxolotyError) -> Int {
        let result = withSlice(route) { routeSlice in session.subscribe(key: routeSlice) }
        switch result {
        case let .subscribed(handle):
            repeat {
                nextSubscriptionID = nextSubscriptionID == .max ? 1 : nextSubscriptionID + 1
            } while subscriptions.contains(where: { $0.id == nextSubscriptionID })
            subscriptions.append((nextSubscriptionID, handle))
            return nextSubscriptionID
        case let .result(result):
            throw ZenohBindingSupport.error(for: result, operation: "Zenoh subscription")
        }
    }

    func unsubscribe(_ subscription: Int) -> ZenohResult {
        guard let index = subscriptions.firstIndex(where: { $0.id == subscription }) else {
            return .invalidArgument
        }
        let result = session.unsubscribe(subscriptions[index].handle)
        if result == .success { subscriptions.remove(at: index) }
        return result
    }

    func poll(_ subscription: Int, into storage: inout ZenohFrameStorage) -> ZenohPollResult {
        guard let index = subscriptions.firstIndex(where: { $0.id == subscription }) else {
            return .result(.invalidArgument)
        }
        return session.poll(from: subscriptions[index].handle, into: &storage)
    }

    func connectedRouterCount() -> ZenohRouterCountResult {
        session.connectedRouterCount()
    }

    func lostRouterCount() -> UInt32 { session.lostRouterCount() }

    func linkStatus() -> ZenohLinkStatus? { session.linkStatus() }

    func memoryStats() -> ZenohSessionMemoryStats? {
        session.memoryStats()
    }

    func declareLiveliness(key: [UInt8]) -> ZenohResult {
        withSlice(key) { session.declareLiveliness(key: $0) }
    }

    func watchLiveliness(key: [UInt8]) -> ZenohResult {
        withSlice(key) { session.watchLiveliness(key: $0) }
    }

    func pollLiveliness() -> ZenohLivelinessPollResult { session.pollLiveliness() }

    private func withSlice<R>(_ bytes: [UInt8], _ body: (ByteSlice) -> R) -> R {
        bytes.withUnsafeBufferPointer { buffer in
            if let base = buffer.baseAddress {
                return body(ByteSlice(bytes: base, length: buffer.count))
            }
            var empty: UInt8 = 0
            return withUnsafePointer(to: &empty) { body(ByteSlice(bytes: $0, length: 0)) }
        }
    }
}
#endif
