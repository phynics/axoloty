// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
import AxolotyWire
import CAxolotyZenoh

/// An opaque handle for one independently managed session subscription.
///
/// The value is only a token. It owns no Zenoh resource and must be treated as
/// stale after unsubscribe or session close.
public struct ZenohSubscription: Equatable {
    fileprivate let handle: OpaquePointer
}

/// The result of declaring one bounded session subscription.
public enum ZenohSubscriptionResult: Equatable {
    /// A live subscription handle was created.
    case subscribed(ZenohSubscription)
    /// The façade rejected the declaration.
    case result(ZenohResult)
}

/// The result of querying the number of connected routers.
public enum ZenohRouterCountResult: Equatable {
    /// The number of routers connected when the query completed.
    case count(UInt32)
    /// The façade could not provide a count.
    case failure(ZenohResult)
}

#if !hasFeature(Embedded)
/// The connections of a session to other hosts.
public struct ZenohLinkStatus: Equatable, Sendable {
    /// Connections that are open now.
    public let count: UInt32
    /// Connections opened since the session opened. A connection that already
    /// existed when the open returned can be missing here.
    public let opened: UInt32
    /// Connections lost since the session opened.
    public let lost: UInt32

    /// Creates a status.
    ///
    /// - Parameters:
    ///   - count: Connections that are open now.
    ///   - opened: Connections opened since the session opened.
    ///   - lost: Connections lost since the session opened.
    public init(count: UInt32 = 0, opened: UInt32 = 0, lost: UInt32 = 0) {
        self.count = count
        self.opened = opened
        self.lost = lost
    }
}

/// The next change of a liveliness token.
public enum ZenohLivelinessPollResult: Equatable {
    /// A token appeared or went away.
    case change(key: [UInt8], isAlive: Bool)
    /// No change waits, or changes were lost, or the poll failed.
    case result(ZenohResult)
}

/// Per-session ready-sample queue and process-wide C allocation statistics.
public struct ZenohSessionMemoryStats: Equatable, Sendable {
    /// Frames currently queued in the session's receive rings.
    public let readySampleCount: Int
    /// Peak frames simultaneously queued in the session's receive rings.
    public let peakReadySampleCount: Int
    /// Payload bytes currently queued in the session's receive rings.
    public let readySampleBytes: Int
    /// Peak payload bytes simultaneously queued in the session's receive rings.
    public let peakReadySampleBytes: Int
    /// Live C façade payload allocations across the process.
    public let activeAllocations: UInt64
    /// Live C façade payload bytes across the process.
    public let activeAllocatedBytes: UInt64
    /// Cumulative C façade payload allocations performed across the process.
    public let totalAllocations: UInt64
    /// Cumulative C façade payload releases performed across the process.
    public let totalReleases: UInt64
}

/// Process-wide C façade allocation counters, readable even after close.
public struct ZenohProcessAllocationStats: Equatable, Sendable {
    /// Live C façade payload allocations across the process.
    public let activeAllocations: UInt64
    /// Live C façade payload bytes across the process.
    public let activeAllocatedBytes: UInt64
    /// Cumulative C façade payload allocations performed across the process.
    public let totalAllocations: UInt64
    /// Cumulative C façade payload releases performed across the process.
    public let totalReleases: UInt64
}
#endif

/// A synchronous owner for one C façade session handle.
///
/// Session lifecycle, subscription, and polling calls must be serialized. The
/// façade registry is fixed and intentionally does not provide locks.
public struct ZenohSession: ~Copyable {
    /// The façade's fixed number of subscriber slots per session.
    public static let maximumSubscriberCount = Int(AXOLOTY_ZENOH_MAX_SUBSCRIBERS)

    private var handle: OpaquePointer?
    private var maximumPayloadBytes: Int

    /// Creates a closed session value.
    public init() {
        handle = nil
        maximumPayloadBytes = 0
    }

    /// Closes an unclosed handle and discards the result.
    /// The façade releases all state for every close outcome.
    deinit {
        if let handle {
            _ = axoloty_zenoh_close(handle)
        }
    }

    /// Opens a session using bounded configuration bytes.
    ///
    /// - Parameter configuration: The session connectivity settings.
    /// - Returns: A structured result. The session is open only on success.
    public mutating func open(configuration: ZenohConfiguration) -> ZenohResult {
        guard handle == nil else { return .invalidArgument }
        guard configuration.maximumPayloadBytes > 0 else { return .invalidArgument }
        #if hasFeature(Embedded)
        guard configuration.maximumPayloadBytes == ZenohFrameStorage.payloadCapacity else {
            return .invalidArgument
        }
        #else
        guard configuration.maximumPayloadBytes <= ZenohFrameStorage.hostedReferencePayloadCapacity,
              let payloadLimit = UInt32(exactly: configuration.maximumPayloadBytes) else {
            return .invalidArgument
        }
        #endif

        var cSession: OpaquePointer?
        var cConfiguration = axoloty_zenoh_config_t()
        cConfiguration.mode = configuration.mode.cMode
        cConfiguration.multicast_scouting_enabled = configuration.multicastScoutingEnabled
        cConfiguration.gossip_scouting_enabled = configuration.gossipScoutingEnabled

        let result: axoloty_zenoh_result_t
        if let endpoint = configuration.connectEndpoint {
            guard endpoint.length >= 0,
                  endpoint.length <= Int(AXOLOTY_ZENOH_MAX_ENDPOINT_BYTES),
                  let endpointLength = UInt32(exactly: endpoint.length) else {
                return .invalidArgument
            }
            result = endpoint.withBytes { bytes, _ in
                cConfiguration.connect_endpoint = bytes.assumingMemoryBound(to: UInt8.self)
                cConfiguration.connect_endpoint_length = endpointLength
                #if hasFeature(Embedded)
                return axoloty_zenoh_open(&cConfiguration, &cSession)
                #else
                return Self.openHosted(configuration, &cConfiguration, payloadLimit, &cSession)
                #endif
            }
        } else {
            #if hasFeature(Embedded)
            result = axoloty_zenoh_open(&cConfiguration, &cSession)
            #else
            result = Self.openHosted(configuration, &cConfiguration, payloadLimit, &cSession)
            #endif
        }

        let translated = ZenohResult(cResult: result)
        if translated == .success {
            handle = cSession
            maximumPayloadBytes = configuration.maximumPayloadBytes
        }
        return translated
    }

    #if !hasFeature(Embedded)
    /// Opens with the endpoint lists, which are borrowed for this call only.
    private static func openHosted(
        _ configuration: ZenohConfiguration,
        _ cConfiguration: inout axoloty_zenoh_config_t,
        _ payloadLimit: UInt32,
        _ cSession: inout OpaquePointer?
    ) -> axoloty_zenoh_result_t {
        withCEndpoints(configuration.furtherConnectEndpoints) { further in
            withCEndpoints(configuration.listenEndpoints) { listen in
                cConfiguration.further_connect_endpoints = further.baseAddress
                cConfiguration.further_connect_endpoint_count = UInt32(further.count)
                cConfiguration.listen_endpoints = listen.baseAddress
                cConfiguration.listen_endpoint_count = UInt32(listen.count)
                guard let certificates = configuration.certificates else {
                    return axoloty_zenoh_open_with_payload_limit(&cConfiguration, payloadLimit, &cSession)
                }
                return certificates.withCSecurity { security in
                    cConfiguration.security = security
                    defer { cConfiguration.security = nil }
                    return axoloty_zenoh_open_with_payload_limit(&cConfiguration, payloadLimit, &cSession)
                }
            }
        }
    }

    private static func withCEndpoints<Result>(
        _ endpoints: [String],
        _ body: (UnsafeBufferPointer<axoloty_zenoh_endpoint_t>) -> Result
    ) -> Result {
        let bytes = endpoints.flatMap(\.utf8)
        return bytes.withUnsafeBufferPointer { buffer in
            var offset = 0
            let slices = endpoints.map { endpoint in
                defer { offset += endpoint.utf8.count }
                return axoloty_zenoh_endpoint_t(
                    bytes: buffer.baseAddress.map { $0 + offset },
                    length: UInt32(clamping: endpoint.utf8.count)
                )
            }
            return slices.withUnsafeBufferPointer(body)
        }
    }
    #endif

    /// Closes this session and reports the façade result.
    ///
    /// - Returns: The close result, or `.notOpen` when already closed.
    @discardableResult
    public mutating func close() -> ZenohResult {
        guard let handle else { return .notOpen }
        let result = ZenohResult(cResult: axoloty_zenoh_close(handle))
        self.handle = nil
        maximumPayloadBytes = 0
        return result
    }

    /// Reads the number of routers connected to this session.
    ///
    /// The query is synchronous and performs no allocation in the Core
    /// wrapper. A successful peer session without a router returns `.count(0)`.
    ///
    /// - Returns: The router count, or the structured façade failure.
    public func connectedRouterCount() -> ZenohRouterCountResult {
        guard let handle else { return .failure(.notOpen) }
        var count: UInt32 = 0
        let result = ZenohResult(cResult: axoloty_zenoh_connected_router_count(handle, &count))
        guard result == .success else { return .failure(result) }
        return .count(count)
    }

    /// Publishes borrowed key and payload bytes synchronously.
    ///
    /// - Parameters:
    ///   - key: A canonical Zenoh key expression.
    ///   - payload: The bytes to publish.
    /// - Returns: A structured façade result.
    public func publish(key: ByteSlice, payload: ByteSlice) -> ZenohResult {
        guard let handle else { return .notOpen }
        guard key.length > 0,
              key.length <= ZenohFrameStorage.keyCapacity,
              payload.length >= 0,
              payload.length <= maximumPayloadBytes,
              let keyLength = UInt32(exactly: key.length),
              let payloadLength = UInt32(exactly: payload.length) else {
            return .invalidArgument
        }
        return key.withBytes { keyBytes, _ in
            payload.withBytes { payloadBytes, _ in
                ZenohResult(cResult: axoloty_zenoh_publish(
                    handle,
                    keyBytes.assumingMemoryBound(to: UInt8.self),
                    keyLength,
                    payloadLength == 0 ? nil : payloadBytes.assumingMemoryBound(to: UInt8.self),
                    payloadLength
                ))
            }
        }
    }

    /// Subscribes to one canonical key expression in an independent queue slot.
    ///
    /// - Parameter key: The bounded key expression to receive.
    /// - Returns: A handle for the subscription, or its structured failure.
    public func subscribe(key: ByteSlice) -> ZenohSubscriptionResult {
        guard let handle else { return .result(.notOpen) }
        guard key.length > 0,
              key.length <= ZenohFrameStorage.keyCapacity,
              let keyLength = UInt32(exactly: key.length) else {
            return .result(.invalidArgument)
        }
        return key.withBytes { bytes, _ in
            var subscription: OpaquePointer?
            let result = ZenohResult(cResult: axoloty_zenoh_subscribe(
                handle,
                bytes.assumingMemoryBound(to: UInt8.self),
                keyLength,
                &subscription
            ))
            if result == .success, let subscription {
                return .subscribed(ZenohSubscription(handle: subscription))
            }
            return .result(result)
        }
    }

    /// Removes exactly one subscription and discards its queued frames.
    ///
    /// - Parameter subscription: A live handle returned by ``subscribe(key:)``.
    /// - Returns: A structured façade result.
    public func unsubscribe(_ subscription: ZenohSubscription) -> ZenohResult {
        guard let handle else { return .notOpen }
        return ZenohResult(cResult: axoloty_zenoh_unsubscribe(handle, subscription.handle))
    }

    /// Polls the oldest frame from one subscription into caller-owned storage.
    ///
    /// This does not change the session, so it can run while another thread
    /// publishes.
    ///
    /// - Parameters:
    ///   - subscription: A live handle returned by ``subscribe(key:)``.
    ///   - storage: The reusable output storage.
    /// - Returns: A frame and its lengths, or the distinct polling result.
    public func poll(
        from subscription: ZenohSubscription,
        into storage: inout ZenohFrameStorage
    ) -> ZenohPollResult {
        guard let handle else { return .result(.notOpen) }
        #if hasFeature(Embedded)
        var keyLength: UInt32 = 0
        var payloadLength: UInt32 = 0
        let result = storage.withMutableBuffers { keyBuffer, payloadBuffer in
            axoloty_zenoh_poll(
                handle,
                subscription.handle,
                keyBuffer.baseAddress,
                UInt32(keyBuffer.count),
                &keyLength,
                payloadBuffer.baseAddress,
                UInt32(payloadBuffer.count),
                &payloadLength
            )
        }
        let translated = ZenohResult(cResult: result)
        guard translated == .success else { return .result(translated) }
        storage.setLengths(key: Int(keyLength), payload: Int(payloadLength))
        return .frame(ZenohFrame(keyLength: Int(keyLength), payloadLength: Int(payloadLength)))
        #else
        storage.release()
        var sample = axoloty_zenoh_sample_t()
        let result = axoloty_zenoh_poll_sample(handle, subscription.handle, &sample)
        let translated = ZenohResult(cResult: result)
        guard translated == .success else {
            axoloty_zenoh_sample_release(&sample)
            return .result(translated)
        }
        let frame = ZenohFrame(keyLength: Int(sample.key_length), payloadLength: Int(sample.payload_length))
        storage.storeOwnedSample(sample)
        return .frame(frame)
        #endif
    }

    #if !hasFeature(Embedded)
    /// Reads how many router connections this client session has lost.
    ///
    /// It also counts a connection that Zenoh replaced at once, which
    /// ``connectedRouterCount()`` cannot show.
    ///
    /// - Returns: The number since the session opened, or zero when it is closed.
    public func lostRouterCount() -> UInt32 {
        guard let handle else { return 0 }
        var count: UInt32 = 0
        _ = axoloty_zenoh_lost_router_count(handle, &count)
        return count
    }

    /// Reads the connections to other hosts, in every mode.
    ///
    /// - Returns: The status, or `nil` when the session is closed or Zenoh
    ///   refuses the query.
    public func linkStatus() -> ZenohLinkStatus? {
        guard let handle else { return nil }
        var status = axoloty_zenoh_link_status_t()
        guard axoloty_zenoh_link_status(handle, &status) == AXOLOTY_ZENOH_OK else { return nil }
        return ZenohLinkStatus(count: status.count, opened: status.opened, lost: status.lost)
    }

    /// Declares that this host is alive, until the session closes.
    ///
    /// - Parameter key: The key of the token, without wildcards.
    /// - Returns: A structured result. A session has one token.
    public func declareLiveliness(key: ByteSlice) -> ZenohResult {
        withLivelinessKey(key, axoloty_zenoh_declare_liveliness)
    }

    /// Starts to watch the tokens of all hosts, until the session closes.
    ///
    /// ``pollLiveliness()`` first returns the tokens that exist already.
    ///
    /// - Parameter key: The key expression of the tokens.
    /// - Returns: A structured result. A session has one watch.
    public func watchLiveliness(key: ByteSlice) -> ZenohResult {
        withLivelinessKey(key, axoloty_zenoh_watch_liveliness)
    }

    private func withLivelinessKey(
        _ key: ByteSlice,
        _ call: (OpaquePointer?, UnsafePointer<UInt8>?, UInt32) -> axoloty_zenoh_result_t
    ) -> ZenohResult {
        guard let handle else { return .notOpen }
        guard key.length > 0, key.length <= ZenohFrameStorage.keyCapacity,
              let keyLength = UInt32(exactly: key.length) else { return .invalidArgument }
        return key.withBytes { bytes, _ in
            ZenohResult(cResult: call(handle, bytes.assumingMemoryBound(to: UInt8.self), keyLength))
        }
    }

    /// Takes the oldest waiting change of a token.
    ///
    /// - Returns: The change, or `.queueEmpty`. After `.queueFull` changes were
    ///   lost, so a token that went away can exist again.
    public func pollLiveliness() -> ZenohLivelinessPollResult {
        guard let handle else { return .result(.notOpen) }
        var length: UInt32 = 0
        var isAlive = false
        var result = AXOLOTY_ZENOH_OK
        let key = [UInt8](unsafeUninitializedCapacity: ZenohFrameStorage.keyCapacity) { buffer, count in
            result = axoloty_zenoh_poll_liveliness(
                handle, buffer.baseAddress, UInt32(buffer.count), &length, &isAlive
            )
            count = Int(length)
        }
        guard result == AXOLOTY_ZENOH_OK else { return .result(ZenohResult(cResult: result)) }
        return .change(key: key, isAlive: isAlive)
    }

    /// Reads ready-sample queue and process-wide allocation statistics for this session.
    public func memoryStats() -> ZenohSessionMemoryStats? {
        guard let handle else { return nil }
        var stats = axoloty_zenoh_memory_stats_t()
        guard axoloty_zenoh_memory_stats(handle, &stats) == AXOLOTY_ZENOH_OK else {
            return nil
        }
        return ZenohSessionMemoryStats(
            readySampleCount: Int(stats.ready_sample_count),
            peakReadySampleCount: Int(stats.peak_ready_sample_count),
            readySampleBytes: Int(stats.ready_sample_bytes),
            peakReadySampleBytes: Int(stats.peak_ready_sample_bytes),
            activeAllocations: stats.active_allocations,
            activeAllocatedBytes: stats.active_allocated_bytes,
            totalAllocations: stats.total_allocations,
            totalReleases: stats.total_releases
        )
    }

    /// Reads process-wide C façade allocation counters.
    public static func processAllocationStats() -> ZenohProcessAllocationStats {
        var activeAllocations: UInt64 = 0
        var activeBytes: UInt64 = 0
        var totalAllocations: UInt64 = 0
        var totalReleases: UInt64 = 0
        axoloty_zenoh_process_allocation_stats(
            &activeAllocations,
            &activeBytes,
            &totalAllocations,
            &totalReleases
        )
        return ZenohProcessAllocationStats(
            activeAllocations: activeAllocations,
            activeAllocatedBytes: activeBytes,
            totalAllocations: totalAllocations,
            totalReleases: totalReleases
        )
    }
    #endif
}

private extension ZenohMode {
    var cMode: axoloty_zenoh_mode_t {
        switch self {
        case .client: AXOLOTY_ZENOH_MODE_CLIENT
        case .peer: AXOLOTY_ZENOH_MODE_PEER
        case .router: AXOLOTY_ZENOH_MODE_ROUTER
        }
    }
}
#endif
