// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
@_spi(AxolotyRuntimeAdapter) import Axoloty
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire
import AxolotyZenohCore
import Foundation

/// Bounded façade and receive-pump sample retention counters for ``ZenohBinding``.
///
/// These counters account for sample storage outside the host runtime: ready
/// samples waiting inside the C façade's per-subscription receive rings, and the active or peak
/// Swift receive-pump poll batch prior to runtime admission.
public struct ZenohBindingRetentionSnapshot: Sendable, Equatable {
    /// Frames currently queued inside the C façade's receive rings.
    public var readySampleFrames: Int
    /// Payload bytes currently queued inside the C façade's receive rings.
    public var readySampleBytes: Int
    /// Peak frames simultaneously queued inside the C façade's receive rings.
    public var peakReadySampleFrames: Int
    /// Peak payload bytes simultaneously queued inside the C façade's receive rings.
    public var peakReadySampleBytes: Int
    /// Frames currently held by the active Swift receive-pump poll batch.
    public var pollBatchFrames: Int
    /// Payload bytes currently held by the active Swift receive-pump poll batch.
    public var pollBatchBytes: Int
    /// Peak frames simultaneously held by a single Swift poll batch.
    public var peakPollBatchFrames: Int
    /// Peak payload bytes simultaneously held by a single Swift poll batch.
    public var peakPollBatchBytes: Int
    /// Configured byte ceiling for one Swift receive-pump poll batch.
    public var pollBatchByteLimit: Int
    /// Live C façade payload allocations across the process.
    public var activeCSampleAllocations: UInt64
    /// Live C façade payload bytes across the process.
    public var activeCSampleBytes: UInt64
}

/// The host runtime transport backed by one serialized Zenoh façade session.
///
/// This binding owns publication, subscription lifecycle, and one bounded
/// receive pump for the façade's per-subscription queues. The default payload
/// limit is 2,048 bytes; its configuration can raise it to 8 MiB.
public final class ZenohBinding: AxolotyRuntimeTransport, @unchecked Sendable {
    /// Optional transport features implemented by this Zenoh adapter.
    public var capabilities: RuntimeTransportCapabilities {
        [.recoveryNotifications, .activityCounters, .profileInterest, .externalRouteSubscriptions]
    }

    /// Immutable maximum encoded payload in bytes supported in both directions.
    public var maximumPayloadBytes: Int {
        min(configuration.maximumPayloadBytes, configuration.receivePayloadCapacity)
    }

    // Process-wide C registry slot reservation and release are atomic inside the
    // C façade, and `z_open()` runs concurrently across distinct sessions.

    /// Runs the lifecycle, the publications and the route changes in order.
    ///
    /// Each of them can wait for a slow router. They wait here and not on the
    /// shared pool of Swift Concurrency. A publication also cannot meet the close
    /// of its session.
    let sessionQueue = DispatchQueue(label: "axoloty.zenoh.session")
    /// Protects the state that the receive pump shares. A publication does not
    /// hold it while it waits, so receiving goes on.
    let stateLock = NSLock()
    let configuration: ZenohBindingConfiguration
    let session: any ZenohBindingSession
    let clock: @Sendable () -> UInt32
    let monotonicNowNanoseconds: @Sendable () -> UInt64
    let routerLossDebounceNanoseconds: UInt64
    let receivePumpIntervalNanoseconds: UInt64
    let aloneLimitNanoseconds: UInt64
    var started = false
    var stopping = false
    var activeNamespace: String?
    var profileSubscriptions: [Int] = []
    var externalSubscriptions: [ExternalSubscription] = []
    var receive: (@Sendable (RuntimeInboundFrame) -> Void)?
    var failureHandler: (@Sendable (RuntimeTransportFailure) -> Void)?
    var recoveryHandler: (@Sendable () -> Void)?
    var diagnostics: RuntimeTransportDiagnostics?
    /// Returns how many more frames the runtime takes now. Without a runtime
    /// there is no limit.
    var receiveRoom: (@Sendable () -> Int)?
    var linkHandler: (@Sendable (RuntimeTransportLinks) -> Void)?
    var liveliness: Liveliness?
    /// Whether the open session has the token and the watch.
    var hasDeclaredLiveliness = false
    /// The links at the last poll.
    var links = ZenohLinkStatus()
    /// The number of links that the runtime knows.
    var reportedLinkCount: UInt32 = 0
    /// New links that do not count yet, the oldest first.
    var unsettledLinks: [UnsettledLinks] = []
    /// A host without links closed its session, and the next one did not open yet.
    var isWithoutSession = false
    /// When the session last had no link, or `nil` while it has one.
    var aloneSinceNanoseconds: UInt64?
    /// A client lost its router, but the runtime was not told, because another
    /// one can take over at once.
    var awaitsReplacedRouter = false
    var hasOpenedSession = false
    var receivePump: Task<Void, Never>?
    var hasObservedRouter = false
    var routerLossBeganAtNanoseconds: UInt64?
    var routerLossReported = false
    var recentPublications = ZenohRecentPublications()
    /// The lost router connections that are already in the possible loss.
    var countedRouterLosses: UInt32 = 0
    /// No router was seen since the last loss, so Zenoh keeps no publication.
    var isRouterAway = false
    /// How many times a loss was recorded.
    var recordedLosses: UInt64 = 0
    var nextSubscriptionCursor = 0
    var pollBatchFrames = 0
    var pollBatchBytes = 0
    var peakPollBatchFrames = 0
    var peakPollBatchBytes = 0
    var peakReadySampleFrames = 0
    var peakReadySampleBytes = 0

    /// A one-second debounce filters short topology changes while remaining
    /// faster than operational retry windows. It is well above the 10 ms poll
    /// interval and within the 0.5–2 s recovery-detection budget.
    static let routerLossDebounceNanoseconds: UInt64 = 1_000_000_000
    static let routerLossFailureDetail = "Zenoh client session lost all connected routers"

    /// Creates a host Zenoh binding.
    ///
    /// - Parameter configuration: Validated bounded connection settings.
    public convenience init(configuration: ZenohBindingConfiguration) {
        self.init(configuration: configuration, session: ZenohFacadeSession())
    }

    /// Creates a binding from settings and maps configuration validation to
    /// the runtime's owned error type.
    ///
    /// - Parameters:
    ///   - mode: Connectivity mode. Defaults to client mode.
    ///   - connectEndpoints: Endpoints of other hosts, at most four. The default
    ///     is `tcp/127.0.0.1:7447` in client mode and none in the other modes.
    ///   - listenEndpoints: Endpoints that accept connections, at most four.
    ///     Router mode needs one, and client mode refuses them.
    ///   - multicastScoutingEnabled: Whether Zenoh multicast scouting is
    ///     enabled. Defaults to the mode's discovery default.
    ///   - gossipScoutingEnabled: Whether peers tell each other about further
    ///     peers. Off by default.
    ///   - security: The certificates for `quic/` endpoints, or `nil` for none.
    ///   - maximumProfileKeyBytes: Maximum profile key length.
    ///   - maximumExternalRoutes: Maximum exact external routes.
    ///   - receiveKeyCapacity: Maximum received key length.
    ///   - receivePayloadCapacity: Maximum received payload length. Defaults to
    ///     `maximumPayloadBytes`.
    ///   - maximumPayloadBytes: Maximum session payload length in bytes.
    ///     Defaults to 2,048 bytes and supports up to 8 MiB (`8 * 1024 * 1024`).
    /// - Throws: ``AxolotyError/invalidConfiguration(option:reason:)`` when a
    ///   setting is outside the validated Zenoh bounds.
    public convenience init(
        mode: ZenohBindingMode = .client,
        connectEndpoints: [String]? = nil,
        listenEndpoints: [String] = [],
        multicastScoutingEnabled: Bool? = nil,
        gossipScoutingEnabled: Bool = false,
        security: ZenohLinkSecurity? = nil,
        maximumProfileKeyBytes: Int = 256,
        maximumExternalRoutes: Int = ZenohBindingConfiguration.maximumExternalRouteCapacity,
        receiveKeyCapacity: Int = ZenohFrameStorage.keyCapacity,
        receivePayloadCapacity: Int? = nil,
        maximumPayloadBytes: Int = ZenohBindingConfiguration.defaultPayloadCapacity
    ) throws(AxolotyError) {
        let configuration: ZenohBindingConfiguration
        do {
            configuration = try ZenohBindingConfiguration(
                mode: mode,
                connectEndpoints: connectEndpoints,
                listenEndpoints: listenEndpoints,
                multicastScoutingEnabled: multicastScoutingEnabled,
                gossipScoutingEnabled: gossipScoutingEnabled,
                security: security,
                maximumProfileKeyBytes: maximumProfileKeyBytes,
                maximumExternalRoutes: maximumExternalRoutes,
                receiveKeyCapacity: receiveKeyCapacity,
                receivePayloadCapacity: receivePayloadCapacity,
                maximumPayloadBytes: maximumPayloadBytes
            )
        } catch {
            throw ZenohBindingSupport.runtimeError(for: error)
        }
        self.init(configuration: configuration)
    }

    init(
        configuration: ZenohBindingConfiguration,
        session: any ZenohBindingSession,
        clock: @escaping @Sendable () -> UInt32 = ZenohBindingSupport.monotonicNowMS,
        receivePumpIntervalNanoseconds: UInt64 = ZenohBindingSupport.receivePumpIntervalNanoseconds,
        monotonicNowNanoseconds: @escaping @Sendable () -> UInt64 = { DispatchTime.now().uptimeNanoseconds },
        routerLossDebounceNanoseconds: UInt64 = ZenohBinding.routerLossDebounceNanoseconds,
        aloneLimitNanoseconds: UInt64 = ZenohBinding.defaultAloneLimitNanoseconds
    ) {
        self.configuration = configuration
        self.session = session
        self.clock = clock
        self.receivePumpIntervalNanoseconds = receivePumpIntervalNanoseconds
        self.monotonicNowNanoseconds = monotonicNowNanoseconds
        self.routerLossDebounceNanoseconds = routerLossDebounceNanoseconds
        self.aloneLimitNanoseconds = aloneLimitNanoseconds
    }

    /// Opens the Zenoh session and starts its bounded receive pump.
    ///
    /// Zenoh's v1 client profile has no broker last-will. The adapter reports
    /// that absence through ``capabilities`` and ignores this optional value.
    ///
    /// - Parameters:
    ///   - receive: Callback for copied inbound frames.
    ///   - lastWill: A runtime last-will value unsupported by Zenoh.
    /// - Throws: ``AxolotyError`` when the Zenoh session cannot start.
    public func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
        lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {
        _ = lastWill
        try await onSessionQueue { () throws(AxolotyError) in try self.startLocked(receive: receive) }
    }

    /// Stores the callback for failures reported by the receive pump.
    ///
    /// - Parameter handler: The runtime's transport-failure callback.
    public func setFailureHandler(
        _ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void
    ) async {
        stateLock.withLock { failureHandler = handler }
    }

    /// Stores the callback invoked once when a reported router outage recovers.
    ///
    /// - Parameter handler: The runtime's soft-recovery callback.
    public func setRecoveryHandler(_ handler: @escaping @Sendable () -> Void) async {
        stateLock.withLock { recoveryHandler = handler }
    }

    /// Stores the runtime-owned transport counter sink.
    ///
    /// - Parameter diagnostics: Shared fixed-size counter sink.
    public func setDiagnostics(_ diagnostics: RuntimeTransportDiagnostics) async {
        stateLock.withLock { self.diagnostics = diagnostics }
    }

    /// Applies one resolved publication or exact external-route transition.
    ///
    /// - Parameter effect: A finished runtime transport effect.
    /// - Throws: ``AxolotyError`` when the binding is stopped or Zenoh rejects
    ///   the operation.
    public func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        try await onSessionQueue { () throws(AxolotyError) in
            switch effect {
            case let .publish(message): try self.publish(message)
            case let .externalRouteActivated(transition):
                try self.changeExternalRoute { () throws(AxolotyError) in
                    try self.activateExternalRoute(transition.route)
                }
            case let .externalRouteDeactivated(transition):
                try self.changeExternalRoute { () throws(AxolotyError) in
                    try self.deactivateExternalRoute(transition.route)
                }
            }
        }
    }

    func onSessionQueue(
        _ work: @escaping @Sendable () throws(AxolotyError) -> Void
    ) async throws(AxolotyError) {
        let result = await withCheckedContinuation { continuation in
            sessionQueue.async {
                do throws(AxolotyError) {
                    try work()
                    continuation.resume(returning: Result<Void, AxolotyError>.success(()))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }
        try result.get()
    }

    /// Returns a snapshot of the samples held outside the host runtime.
    public func retentionSnapshot() -> ZenohBindingRetentionSnapshot {
        stateLock.withLock {
            let stats = session.memoryStats()
            let processStats = ZenohSession.processAllocationStats()
            if let stats {
                peakReadySampleFrames = max(peakReadySampleFrames, stats.peakReadySampleCount)
                peakReadySampleBytes = max(peakReadySampleBytes, stats.peakReadySampleBytes)
            }
            return ZenohBindingRetentionSnapshot(
                readySampleFrames: stats?.readySampleCount ?? 0,
                readySampleBytes: stats?.readySampleBytes ?? 0,
                peakReadySampleFrames: peakReadySampleFrames,
                peakReadySampleBytes: peakReadySampleBytes,
                pollBatchFrames: pollBatchFrames,
                pollBatchBytes: pollBatchBytes,
                peakPollBatchFrames: peakPollBatchFrames,
                peakPollBatchBytes: peakPollBatchBytes,
                pollBatchByteLimit: pollBatchByteLimit,
                activeCSampleAllocations: processStats.activeAllocations,
                activeCSampleBytes: processStats.activeAllocatedBytes
            )
        }
    }

    var pollBatchByteLimit: Int {
        max(configuration.receivePayloadCapacity, ZenohBindingSupport.defaultPollBatchByteLimit)
    }

    /// Stops and joins the receive pump, then closes the session and releases
    /// subscription and callback state.
    ///
    /// A close error during an intentional stop is ignored. Shutdown must not
    /// report a transport failure that could request reconnect handling.
    public func stop() async {
        let pump = stateLock.withLock { () -> Task<Void, Never>? in
            guard started else { return nil }
            started = false
            stopping = true
            let pump = receivePump
            receivePump = nil
            return pump
        }
        guard let pump else { return }
        pump.cancel()
        await pump.value
        await withCheckedContinuation { continuation in
            sessionQueue.async {
                self.closeSession()
                continuation.resume()
            }
        }
    }

    private func closeSession() {
        stateLock.withLock {
            if let stats = session.memoryStats() {
                peakReadySampleFrames = max(peakReadySampleFrames, stats.peakReadySampleCount)
                peakReadySampleBytes = max(peakReadySampleBytes, stats.peakReadySampleBytes)
            }
            activeNamespace = nil
            profileSubscriptions.removeAll(keepingCapacity: true)
            externalSubscriptions.removeAll(keepingCapacity: true)
            diagnostics?.setActiveExternalSubscriptions(0)
            receive = nil
            // The receive pump ended before this, so a loss can still be unseen.
            if configuration.mode != .client { pollLinksLocked() }
            // The router can be gone, but not long enough for a failure report.
            countLostRoutersLocked()
            if routerLossBeganAtNanoseconds != nil { recordPossibleLossLocked() }
            hasObservedRouter = false
            routerLossBeganAtNanoseconds = nil
            routerLossReported = false
            nextSubscriptionCursor = 0
            pollBatchFrames = 0
            pollBatchBytes = 0
            if !isWithoutSession { _ = session.close() }
            isWithoutSession = false
            forgetLinksLocked()
            stopping = false
        }
    }

    /// Declares the two bounded Coaty profile-interest key expressions.
    ///
    /// The active namespace cannot be changed in place. If a prior activation
    /// left retained handles after rollback failed, first deactivate that same
    /// namespace; a repeated activation with incomplete retained state fails
    /// rather than silently duplicating or losing subscriptions.
    ///
    /// - Parameter namespace: The runtime's immutable Coaty namespace.
    /// - Throws: ``AxolotyError`` when the binding is stopped, a different
    ///   namespace is active, retained state is incomplete, or Zenoh rejects a
    ///   declaration.
    public func activateProfileInterest(namespace: String) async throws(AxolotyError) {
        try await onSessionQueue { () throws(AxolotyError) in
            try self.activateProfileInterestLocked(namespace: namespace)
        }
    }

    /// Removes exactly the two profile-interest subscriptions for `namespace`.
    ///
    /// Deactivation is a no-op when the binding is stopped. Runtime shutdown
    /// may reach this method after transport startup failed. The runtime's
    /// reconnect ordering deactivates while started, then stops and starts the
    /// binding before reactivating its immutable namespace.
    ///
    /// - Parameter namespace: The namespace passed to
    ///   ``activateProfileInterest(namespace:)``.
    ///   A different namespace is a no-op.
    /// - Throws: ``AxolotyError`` when Zenoh rejects an undeclaration.
    public func deactivateProfileInterest(namespace: String) async throws(AxolotyError) {
        try await onSessionQueue { () throws(AxolotyError) in
            try self.deactivateProfileInterestLocked(namespace: namespace)
        }
    }

    /// Forwards one owned transport failure to the runtime callback.
    ///
    /// The receive pump uses this seam for asynchronous façade failures.
    func reportFailure(_ failure: RuntimeTransportFailure) {
        let handler = stateLock.withLock { () -> (@Sendable (RuntimeTransportFailure) -> Void)? in
            guard started && !stopping else { return nil }
            diagnostics?.recordSessionFailure()
            return failureHandler
        }
        handler?(failure)
    }

    func reportRecovery() {
        let handler = stateLock.withLock { started && !stopping ? recoveryHandler : nil }
        handler?()
    }

    private func activateExternalRoute(_ route: [UInt8]) throws(AxolotyError) {
        try ZenohBindingSupport.validateExternalRoute(route)
        if let index = externalSubscriptions.firstIndex(where: { $0.route == route }) {
            externalSubscriptions[index].referenceCount += 1
            return
        }
        guard externalSubscriptions.count < configuration.maximumExternalRoutes else {
            throw AxolotyError.runtime(code: .capacityExceeded, reason: "Zenoh external-route table is full")
        }
        // Without a session, the next one subscribes to all recorded routes.
        let subscription = try isWithoutSession ? 0 : session.subscribe(route: route)
        externalSubscriptions.append(ExternalSubscription(
            route: route,
            subscription: subscription,
            referenceCount: 1
        ))
        diagnostics?.setActiveExternalSubscriptions(UInt64(externalSubscriptions.count))
    }

    private func deactivateExternalRoute(_ route: [UInt8]) throws(AxolotyError) {
        guard let index = externalSubscriptions.firstIndex(where: { $0.route == route }) else { return }
        if externalSubscriptions[index].referenceCount > 1 {
            externalSubscriptions[index].referenceCount -= 1
            return
        }
        // The façade fails only for a closed session or a handle that is no
        // longer live, so the record is of no use after a failure either.
        let removed = externalSubscriptions.remove(at: index)
        diagnostics?.setActiveExternalSubscriptions(UInt64(externalSubscriptions.count))
        guard !isWithoutSession else { return }
        let result = session.unsubscribe(removed.subscription)
        try ZenohBindingSupport.requireSuccess(result, operation: "Zenoh external-route unsubscription")
    }

    private func startLocked(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void
    ) throws(AxolotyError) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard !started, !stopping else {
            throw AxolotyError.runtime(code: .notStarted, reason: "Zenoh binding is already started")
        }
        do {
            try openSessionLocked()
        } catch {
            diagnostics?.recordSessionFailure()
            throw error
        }
        hasObservedRouter = false
        routerLossBeganAtNanoseconds = nil
        routerLossReported = false
        recentPublications.removeAll()
        countedRouterLosses = 0
        isRouterAway = false
        self.receive = receive
        started = true
        pollLinksLocked()
        startReceivePumpLocked()
    }

    func openSessionLocked() throws(AxolotyError) {
        try configuration.security?.requireReadableFiles()
        let refusals = ZenohCertificateRefusals(.current(onlyConnecting: true))
        let result = session.open(configuration: configuration)
        if result == .transportError, configuration.security != nil {
            throw ZenohCertificateRefusals.openFailure(
                before: refusals, after: ZenohCertificateRefusals(.current(onlyConnecting: true))
            )
        }
        try ZenohBindingSupport.requireSuccess(result, operation: "Zenoh session open")
        hasDeclaredLiveliness = false
        if hasOpenedSession { diagnostics?.recordReconnect() }
        hasOpenedSession = true
        diagnostics?.recordSessionOpen()
    }

    private func requireStartedLocked() throws(AxolotyError) {
        guard started else {
            throw AxolotyError.runtime(code: .notStarted, reason: "Zenoh binding is not started")
        }
    }

    private func changeExternalRoute(_ change: () throws(AxolotyError) -> Void) throws(AxolotyError) {
        stateLock.lock()
        defer { stateLock.unlock() }
        try requireStartedLocked()
        try change()
    }

    /// Publishes without the lock, because Zenoh can wait 5 seconds for a slow router.
    ///
    /// The session stays open meanwhile: `sessionQueue` also runs its close.
    private func publish(_ message: RuntimeOutboundMessage) throws(AxolotyError) {
        let lossesBefore = try lossesBeforePublication()
        guard message.payload.count <= configuration.maximumPayloadBytes else {
            throw AxolotyError.invalidArgument(
                argument: "payload",
                reason: "must not exceed \(configuration.maximumPayloadBytes) bytes"
            )
        }
        // Without a session nobody is linked, so the message reaches nobody, as
        // with a session that has no links.
        if !stateLock.withLock({ isWithoutSession }) {
            try ZenohBindingSupport.requireSuccess(
                session.publish(route: Array(message.route.utf8), payload: message.payload),
                operation: "Zenoh publication"
            )
        }
        stateLock.withLock {
            diagnostics?.recordPublishedFrame()
            recordRecentPublicationLocked(lossesBefore: lossesBefore)
        }
    }

    private func lossesBeforePublication() throws(AxolotyError) -> UInt64 {
        stateLock.lock()
        defer { stateLock.unlock() }
        try requireStartedLocked()
        return recordedLosses
    }

    /// Zenoh accepts publications without a router and does not keep them. For a
    /// peer or router without links, that is normal and not a loss.
    ///
    /// - Parameter lossesBefore: The losses recorded before the publication. A
    ///   connection that was lost since then may have taken it, also when the
    ///   router is back.
    private func recordRecentPublicationLocked(lossesBefore: UInt64) {
        guard configuration.mode == .client || links.count > 0 || recordedLosses != lossesBefore else { return }
        if isRouterAway || recordedLosses != lossesBefore {
            diagnostics?.recordPossibleLoss(1)
        } else {
            // A stuck publication ends late, so the time after it counts.
            recentPublications.record(atNanoseconds: monotonicNowNanoseconds())
        }
    }

    /// Finds connections that ended since the last call.
    ///
    /// When a router does not read for 5 seconds, Zenoh closes the connection.
    /// It then drops publications for some seconds, but still counts the router.
    /// The router can also be back before a poll sees that it was away.
    func countLostRoutersLocked() {
        guard configuration.mode == .client else { return }
        let losses = session.lostRouterCount()
        guard losses != countedRouterLosses else { return }
        countedRouterLosses = losses
        awaitsReplacedRouter = true
        recordPossibleLossLocked()
    }

    /// Records the publications that the lost router may not have received.
    func recordPossibleLossLocked() {
        isRouterAway = configuration.mode == .client
        recordedLosses += 1
        let count = recentPublications.take(before: routerLossBeganAtNanoseconds ?? monotonicNowNanoseconds())
        if count > 0 { diagnostics?.recordPossibleLoss(count) }
    }

    private func activateProfileInterestLocked(namespace: String) throws(AxolotyError) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard started else {
            throw AxolotyError.runtime(code: .notStarted, reason: "Zenoh binding is not started")
        }
        if activeNamespace == namespace {
            guard isWithoutSession || profileSubscriptions.count == 2 else {
                throw AxolotyError.runtime(
                    code: .subscriptionFailed,
                    reason: "Zenoh profile interest has incomplete subscription state"
                )
            }
            return
        }
        guard activeNamespace == nil else {
            throw AxolotyError.invalidConfiguration(
                option: "namespace",
                reason: "Zenoh profile interest is already active for another namespace"
            )
        }
        try ZenohBindingSupport.validateNamespace(namespace)

        // The others must see the token before the first object of this host.
        if !isWithoutSession { try declareLivelinessLocked(namespace: namespace) }
        // Without a session, the next one subscribes to the active namespace.
        let installed = try isWithoutSession ? [] : installProfileSubscriptions(namespace: namespace)
        profileSubscriptions = installed
        activeNamespace = namespace
    }

    func installProfileSubscriptions(namespace: String) throws(AxolotyError) -> [Int] {
        var installed: [Int] = []
        for route in ZenohBindingSupport.profileInterestRoutes(namespace: namespace) {
            do {
                installed.append(try session.subscribe(route: Array(route.utf8)))
            } catch {
                var rollbackError: AxolotyError?
                var remaining: [Int] = []
                for subscription in installed {
                    let result = session.unsubscribe(subscription)
                    if result != .success {
                        remaining.append(subscription)
                        if rollbackError == nil {
                            rollbackError = ZenohBindingSupport.error(
                                for: result,
                                operation: "Zenoh profile subscription rollback"
                            )
                        }
                    }
                }
                if let rollbackError {
                    profileSubscriptions = remaining
                    activeNamespace = remaining.isEmpty ? nil : namespace
                    throw AxolotyError.runtime(
                        code: .subscriptionFailed,
                        reason: "Profile subscription failed: \(error.userFriendlyMessage); " +
                            "rollback failed: \(rollbackError.userFriendlyMessage)"
                    )
                }
                throw error
            }
        }
        return installed
    }

    private func deactivateProfileInterestLocked(namespace: String) throws(AxolotyError) {
        stateLock.lock()
        defer { stateLock.unlock() }
        guard started else { return }
        guard activeNamespace == namespace else { return }

        var firstError: AxolotyError?
        var remaining: [Int] = []
        for subscription in isWithoutSession ? [] : profileSubscriptions {
            let result = session.unsubscribe(subscription)
            if result == .success { continue }
            if firstError == nil {
                firstError = ZenohBindingSupport.error(
                    for: result,
                    operation: "Zenoh profile unsubscription"
                )
            }
            remaining.append(subscription)
        }
        profileSubscriptions = remaining
        if remaining.isEmpty { activeNamespace = nil }
        if let firstError { throw firstError }
    }

}
#endif
