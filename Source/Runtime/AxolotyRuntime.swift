// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyObjectModel
@_spi(AxolotyProtocol) import AxolotyWire
import Foundation
import Synchronization

/// Routes transport callbacks into the current bounded ingress stream.
///
/// A transport may retain its receive callback across a soft recovery, while
/// each runtime ingress pump belongs to one transport epoch.
final class RuntimeTransportIngressRelay: Sendable {
    typealias Overflow = (epoch: UInt64, rejection: RuntimeRetentionRejection?)

    private struct State: Sendable {
        var epoch: UInt64 = 0
        var firstOverflow: Overflow?
        var capacity = 0
        /// Frames in the stream that the ingress pump has not taken yet.
        var waitingFrames = 0
        /// Whether the ingress pump of this epoch takes frames.
        var isRead = false
        var continuation: AsyncStream<RuntimeIngress>.Continuation?
    }

    private let state = Mutex(State())
    let budget: RuntimeFrameBudget?
    let maximumRouteBytes: Int
    let maximumPayloadBytes: Int?

    init(budget: RuntimeFrameBudget?, maximumRouteBytes: Int, maximumPayloadBytes: Int? = nil) {
        self.maximumPayloadBytes = maximumPayloadBytes
        self.budget = budget
        self.maximumRouteBytes = maximumRouteBytes
    }

    func install(
        _ continuation: AsyncStream<RuntimeIngress>.Continuation, epoch: UInt64, capacity: Int
    ) {
        state.withLock { state in
            state.continuation = continuation
            state.epoch = epoch
            state.capacity = capacity
            state.waitingFrames = 0
            state.isRead = false
            state.firstOverflow = nil
        }
    }

    /// Notes that the ingress pump of `epoch` now takes frames.
    func startReading(epoch: UInt64) {
        state.withLock { state in
            if state.epoch == epoch { state.isRead = true }
        }
    }

    /// Counts a frame that the ingress pump of `epoch` took from the stream.
    func frameTaken(epoch: UInt64) {
        state.withLock { state in
            if state.epoch == epoch, state.waitingFrames > 0 { state.waitingFrames -= 1 }
        }
    }

    /// How many more frames a transport that can hold frames back should pass on.
    ///
    /// Half of the queue stays free. A hosted runtime also needs a free payload
    /// reservation for each frame. Running handlers and the frame in processing
    /// hold reservations too, so the queue length is not enough.
    /// While nothing reads the queue, received frames are discarded, so there is
    /// no reason to hold them back.
    var room: Int { state.withLock { roomLocked($0) } }

    /// Whether a transport that can wait only briefly should do so now.
    ///
    /// Running handlers can hold all payload reservations for any time. A wait
    /// helps only while the pump has frames to take. During a start it would
    /// hold up the acknowledgements that the start waits for.
    var isFull: Bool {
        state.withLock { state in
            state.isRead && state.waitingFrames > 0 && roomLocked(state) == 0
        }
    }

    private func roomLocked(_ state: State) -> Int {
        guard state.continuation != nil, state.firstOverflow == nil else { return .max }
        let queueRoom = max(1, state.capacity / 2) - state.waitingFrames
        return max(0, min(queueRoom, budget?.room ?? .max))
    }

    func finish() {
        state.withLock { state in
            state.continuation?.finish()
            state.continuation = nil
        }
    }

    /// The first frame this epoch's queue refused. Later frames are refused too.
    var overflow: Overflow? { state.withLock { $0.firstOverflow } }

    func yield(_ frame: RuntimeInboundFrame) -> Overflow? {
        state.withLock { state -> Overflow? in
            guard let continuation = state.continuation, state.firstOverflow == nil else { return nil }
            do throws(RuntimeRetentionRejection) {
                let input = try RuntimeIngress(
                    frame, budget: budget, maximumRouteBytes: maximumRouteBytes, maximumPayloadBytes: maximumPayloadBytes
                )
                if case .enqueued = continuation.yield(input) {
                    state.waitingFrames += 1
                    return nil
                }
                state.firstOverflow = (state.epoch, nil)
            } catch {
                state.firstOverflow = (state.epoch, error)
            }
            return state.firstOverflow
        }
    }

}

/// Why a session that starts or reconnects cannot carry a running runtime.
/// The cause already has its own diagnostic.
struct RuntimeUnusableSession: Error {
    let code: AxolotyError.RuntimeErrorCode
    let detail: String
}

/// Losses, recoveries and send failures, in the order in which they were reported.
///
/// Whoever reports a notice adds it here at once and starts one task for it.
/// Tasks can reach the executor in any order, so each one takes the oldest
/// notice. A loss is therefore handled before the recovery that followed it.
final class RuntimeTransportNotices: Sendable {
    enum Notice: Equatable, Sendable {
        case lost(RuntimeTransportFailure, callbackEpoch: UInt64)
        case recovered(callbackEpoch: UInt64)
        case sendFailed(RuntimeTransportFailure, epoch: UInt64)
    }

    /// The most notices that wait at the same time.
    static let limit = 8
    private let waiting = Mutex<[Notice]>([])

    /// Adds a notice. A full queue drops its oldest notice first.
    ///
    /// A repeated recovery is not added. The remaining notices therefore still
    /// hold the last loss and what followed it, which decides the final state.
    /// The diagnostics do not count a dropped loss.
    ///
    /// - Returns: Whether one more notice waits and needs a task.
    func append(_ notice: Notice) -> Bool {
        waiting.withLock { notices in
            if case .recovered = notice, notices.last == notice { return false }
            let isFull = notices.count == Self.limit
            if isFull { notices.removeFirst() }
            notices.append(notice)
            return !isFull
        }
    }

    func takeOldest() -> Notice? {
        waiting.withLock { $0.isEmpty ? nil : $0.removeFirst() }
    }
}

// The executor deliberately keeps lifecycle, ingress, dispatch, and handler
// supervision in one serialized owner. Keep this suppression scoped to the
// owner rather than weakening the repository-wide type-size rule.
// swiftlint:disable:next type_body_length
actor ProtocolExecutor {
    static let presenceTickMS: UInt64 = 50

    let definition: RuntimeDefinition
    let transport: AxolotyRuntimeTransport
    /// The binding's single wire profile, read once at composition time.
    let wireProfile: WireProfile
    /// The object and request table. Its rows bound
    /// ``RuntimeCapacities/protocolMaximumObjects``.
    static let objectCapacity = 256
    var processor: ProtocolProcessor<256>
    var actionSink = RuntimeActionSink()
    /// Actions retained for ``conformanceObservation()``. Every other buffer
    /// owned by this executor is capacity-bounded; this one must be too, or a
    /// production runtime that never calls the conformance SPI accumulates one
    /// copied action per dispatched action for the life of the instance. Bound
    /// it to the configured dispatch capacity and drop the oldest entry so a
    /// draining consumer still observes the most recent activity.
    var conformanceActions: [OwnedProtocolAction] = []
    /// One-way operations accepted while the transport is reconnecting.
    /// This queue is bounded by the dispatch capacity and is replayed in
    /// publication order after a successful reconnect.
    var offlineOperations: [RuntimeHeld<RuntimeOperation>] = []
    var flushingOfflineOperations = false
    /// Publications that wait for room, oldest first, at most `dispatch`.
    var publicationWaiters: [RuntimePublicationWaiter] = []
    var lastPublicationWaiterID: UInt64 = 0
    var retriesPublicationWaiters = false
    var servesPublicationWaiters = false
    var state: RuntimeLifecycleState = .stopped
    private var stopTask: Task<Void, Never>?
    /// Bounds the whole of ``stop()``. Tests shorten it before stopping.
    var shutdownDeadline: Duration = .seconds(5)
    private(set) var shutdownDeadlinePassed = false
    /// The readers of ``states()``. They go at the first terminal state.
    var stateStreams: [UInt64: AsyncStream<RuntimeState>.Continuation] = [:]
    var lastStateStreamID: UInt64 = 0
    private var terminationWaiters: [UInt64: CheckedContinuation<RuntimeLifecycleState, Never>] = [:]
    private var lastTerminationWaiterID: UInt64 = 0
    /// Scoped requests and observations, in installation order.
    var scopes: [RuntimeScope] = []
    /// Experimental readers share this actor and at most one additional sleeper.
    var orderedReaders: [OrderedSubscription] = []
    var orderedDeadline: UInt64?
    var orderedDeadlineTask: Task<Void, Never>?
    /// Never reused, so a late retirement cannot reach a newer scope.
    var lastScopeID: UInt64 = 0
    /// Shared by all scopes of a hosted runtime.
    let scopeBudget: RuntimeFrameBudget?
    private(set) var hasStarted = false
    var lifecycleAdvertisementActive = false
    var lifecycleEffectInFlight = false
    var lifecycleEffectWaiters: [CheckedContinuation<Void, Never>] = []
    var activeHandlers = 0
    var handlerInFlight: [Int: Int] = [:]
    var nextHandlerID: UInt64 = 1
    var handlerTasks: [UInt64: Task<Void, Never>] = [:]
    var terminalFailureValue: (AxolotyError.RuntimeErrorCode, String)?
    var failureTeardownScheduled = false
    let transportIngressRelay: RuntimeTransportIngressRelay
    let ingressBudget: RuntimeFrameBudget?
    /// Holds unread events, so that they cannot use up `ingressBudget`.
    let eventBudget: RuntimeFrameBudget?
    let outboundBudget: RuntimeFrameBudget?
    var frameCodec: WireCodec {
        WireCodec(profile: wireProfile, maximumPayloadBytes: definition.capacities.protocolMaximumPayloadBytes)
    }
    nonisolated let transportNotices = RuntimeTransportNotices()
    nonisolated let linkReports = RuntimeLinkReports()
    var links = RuntimeLinkState()
    nonisolated let livelinessChanges = RuntimeLivelinessChanges()
    /// Hosts whose liveliness token went away, and when.
    var absentHosts: [RuntimeHostStart: UInt64] = [:]
    private var softRecoveryEpoch: UInt64?
    private var recoveredDuringSoftRecovery = false
    var transportEpoch: UInt64 = 0
    var transportCallbackEpoch: UInt64?
    /// Whether the transport reported this attempt's session lost.
    var sessionLost = false
    /// Admitted frames that wait for `.running`.
    var transportIngressStream: AsyncStream<RuntimeIngress>?
    var transportIngressTask: Task<Void, Never>?
    var outboundContinuation: AsyncStream<Int>.Continuation?
    var outboundTask: Task<Void, Never>?
    var outboundQueued = 0
    /// Effects handed to the outbound pump that have not yet been confirmed
    /// delivered, in publication order. The pump and this queue stay aligned
    /// until the task has joined. Recovery replays eligible effects from the
    /// queue before admitting new work.
    var pendingOutboundEffects: [RuntimeHeld<RuntimeQueuedTransportEffect>] = []
    /// Release effects share FIFO ordering with ordinary work,
    /// but have one reserved slot per association in the host processor.
    var pendingReleases = 0
    var remainingReleaseCapacity: Int {
        RuntimeActionSink.releaseCapacity - pendingReleases
    }
    /// Handler replies that wait beyond the dispatch capacity.
    ///
    /// Each handler of a request that runs holds one of `handlersInFlight` places
    /// for its reply, so ordinary publications cannot take it. A reply uses the
    /// place only when the dispatch queue is full.
    var pendingReservedReplies = 0
    var remainingReplyCapacity: Int {
        definition.capacities.handlersInFlight - pendingReservedReplies
    }
    var remainingOutboundCapacity: Int {
        definition.capacities.dispatch - (pendingOutboundEffects.count - pendingReleases - pendingReservedReplies)
    }
    /// Whether the dispatch queue takes another IO value.
    var hasRoomForIoPublication: Bool {
        outboundQueued - pendingReservedReplies < definition.capacities.dispatch
    }
    /// Exact external route references that the transport holds.
    ///
    /// `processor.resetTransport()` forgets their associations on failure,
    /// but a soft recovery keeps the transport session and its subscriptions.
    /// `transportRecovered()` releases these routes before peers re-associate.
    /// Bounded by the processor's association capacity and the transport's
    /// route table; cleared whenever the transport is stopped.
    var transportExternalRoutes: [OwnedExternalRouteTransition] = []
    /// When an external route failure was last reported, and how many followed.
    var externalRouteFailureReportMS: UInt64?
    var unreportedExternalRouteFailures = 0
    /// The part of `possiblyLostFrames` that a diagnostic has named.
    var reportedPossibleLoss: UInt64 = 0
    var diagnosticsSnapshotValue = RuntimeDiagnostics()
    let transportDiagnostics = RuntimeTransportDiagnostics()
    var diagnosticSequence: UInt64 = 0
    var pendingRequestCapabilities: [UUID16: ProtocolCapability] = [:]
    private var pendingReconnectCause: RuntimeReconnectCause = .requested
    private var reconnectsInFlight = 0
    /// `nil` unless the runtime was started with a policy that reconnects by itself.
    var automaticReconnect: RuntimeAutomaticReconnect?
    var typedIoState: RuntimeTypedIoState
    var pendingTypedIoToken: RuntimeTypedIoPublicationToken? = nil
    var typedIoFlushAttempts = 0
    var runtimeModuleTasks: [Task<Void, Never>] = []
    /// Set by the shutdown, which can run while a module still starts.
    var runtimeModulesStopped = false
    let eventRegistrations: [RuntimeEventRegistration]

    private let eventStream: @Sendable () -> AsyncStream<RuntimeEvent>
    let eventContinuation: RuntimeEventSink<RuntimeEvent>
    let diagnosticStream: AsyncStream<RuntimeDiagnostic>
    let diagnosticContinuation: AsyncStream<RuntimeDiagnostic>.Continuation
    let presencePolicy: ProtocolPresencePolicy
    let presenceClock: RuntimePresenceClock
    /// One random owner epoch per runtime instance, not per process.
    let presenceEpoch: Int
    var localPresence: [LocalPresenceRecord] = []
    /// Leases of peer objects without a slot in the processor's table.
    var peerLeases = RuntimePeerLeases()
    /// Lower bound for the event time of peer Advertise and Deadvertise events.
    var peerPresenceBoundMS: UInt64?
    var nextPresenceBatchID: UInt64 = 0
    var presenceTask: Task<Void, Never>?
    var presenceRefreshDeferred = false
    let presenceExpiryStream: AsyncStream<RuntimePresenceExpiry>
    let presenceExpiryContinuation: AsyncStream<RuntimePresenceExpiry>.Continuation

    init(
        definition: RuntimeDefinition,
        transport: AxolotyRuntimeTransport,
        presence environment: RuntimePresenceEnvironment
    ) {
        let capacities = definition.capacities
        let ingress = capacities.hosted.map(RuntimeFrameBudget.init)
        self.ingressBudget = ingress
        self.eventBudget = capacities.hosted.map { RuntimeFrameBudget($0.eventShare) }
        self.scopeBudget = capacities.hosted.map { RuntimeFrameBudget($0.scopeShare) }
        self.outboundBudget = capacities.hosted.map(RuntimeFrameBudget.init)
        self.transportIngressRelay = RuntimeTransportIngressRelay(
            budget: ingress, maximumRouteBytes: capacities.protocolMaximumTopicBytes,
            maximumPayloadBytes: capacities.enforcesPublicationLimits ? capacities.protocolMaximumPayloadBytes : nil
        )
        self.definition = definition
        self.transport = transport
        let wireProfile = transport.wireProfile
        self.wireProfile = wireProfile
        self.presencePolicy = wireProfile == .axoloty1CBOR ? definition.presencePolicy : .disabled
        self.presenceClock = environment.clock
        self.presenceEpoch = environment.ownerEpoch ?? Int.random(in: 1...Int(Int32.max))
        // One call: in a debug build, each call in this function takes stack
        // space for a whole processor.
        do {
            self.processor = try ProtocolProcessor<256>(
                capabilities: capacities.protocolCapabilities,
                wireCodec: WireCodec(profile: wireProfile),
                maximumPayloadBytes: capacities.protocolMaximumPayloadBytes,
                maximumObjects: capacities.protocolMaximumObjects,
                maximumPendingCorrelations: capacities.protocolMaximumPendingCorrelations,
                presencePolicy: presencePolicy
            )
        } catch {
            preconditionFailure("unreachable: presence is enabled for axoloty/1 only")
        }
        self.processor.localSourceID = definition.sourceID
        // One withdrawal must fit the release actions of `RuntimeActionSink`.
        self.processor.limitAssociations(to: RuntimeActionSink.releaseCapacity)
        self.eventRegistrations = definition.registrations.eventRegistrations
        self.typedIoState = RuntimeTypedIoState(registrations: definition.registrations)
        if capacities.hosted != nil {
            let events = RuntimeHostedEvents<RuntimeEvent>(capacity: capacities.stream, keepNewest: true)
            self.eventStream = { events.stream() }
            self.eventContinuation = .hosted(events)
        } else {
            let events = AsyncStream<RuntimeEvent>.makeStream(bufferingPolicy: .bufferingNewest(capacities.stream))
            self.eventStream = { events.stream }
            self.eventContinuation = .legacy(events.continuation)
        }
        let diagnostics = AsyncStream<RuntimeDiagnostic>.makeStream(
            bufferingPolicy: .bufferingOldest(definition.capacities.stream)
        )
        self.diagnosticStream = diagnostics.stream
        self.diagnosticContinuation = diagnostics.continuation
        // All leases can end in one presence tick.
        let presenceExpiries = AsyncStream<RuntimePresenceExpiry>.makeStream(
            bufferingPolicy: .bufferingOldest(
                max(capacities.stream, capacities.protocolMaximumObjects)
                    + RuntimePeerLeases.defaultCapacity + capacities.protocolMaximumObjects
            )
        )
        self.peerLeases = RuntimePeerLeases(reserve: capacities.protocolMaximumObjects)
        self.presenceExpiryStream = presenceExpiries.stream
        self.presenceExpiryContinuation = presenceExpiries.continuation
        if presencePolicy == .disabled { presenceExpiries.continuation.finish() }
        self.diagnosticsSnapshotValue.linkCount = transport is any RuntimeLinkReportingTransport ? 0 : nil
        self.diagnosticsSnapshotValue.diagnosticCapacity = definition.capacities.stream
        self.diagnosticsSnapshotValue.capabilities = RuntimeCapabilityInformation(
            protocolCapabilities: definition.capacities.protocolCapabilities,
            transportCapabilities: transport.capabilities,
            wireProfile: wireProfile,
            maximumPayloadBytes: definition.capacities.protocolMaximumPayloadBytes,
            maximumObjects: definition.capacities.protocolMaximumObjects,
            maximumPendingCorrelations: definition.capacities.protocolMaximumPendingCorrelations,
            diagnosticCapacity: definition.capacities.stream
        )
    }

    func start() async -> AxolotyError? {
        switch state {
        case .running:
            return .runtime(code: .notStarted, reason: "runtime is already running")
        case .closed:
            return .runtime(code: .notStarted, reason: "runtime is closed")
        case .starting, .reconnecting, .stopping:
            return .runtime(code: .notStarted, reason: "runtime lifecycle transition is already in progress")
        case .failed:
            return .runtime(code: .notStarted, reason: "runtime failed; construct a new instance")
        case .stopped:
            guard !hasStarted else {
                return .runtime(code: .notStarted, reason: "runtime instances are single-use; construct a new instance")
            }
            break
        }
        guard definition.capacities.protocolMaximumPayloadBytes <= transport.maximumPayloadBytes else {
            return .invalidConfiguration(
                option: "protocolMaximumPayloadBytes",
                reason: "runtime payload limit exceeds the transport's declared capacity"
            )
        }
        if definition.presence != nil, wireProfile != .axoloty1CBOR {
            return .invalidConfiguration(
                option: "presence",
                reason: "soft-state presence requires the axoloty/1 profile"
            )
        }
        if definition.moduleCount > 0, wireProfile != .coaty3JSON {
            return .invalidConfiguration(
                option: "modules",
                reason: "IO routing and SensorThings modules require the coaty/3 JSON profile"
            )
        }
        let lifecycleCount = definition.ioEndpointCount + (definition.identity == nil ? 0 : 1)
        guard lifecycleCount <= definition.capacities.protocolMaximumObjects else {
            return .invalidConfiguration(option: "protocolMaximumObjects", reason: "not enough lifecycle object slots")
        }
        let lastWill: RuntimeTransportLastWill?
        do {
            if definition.capacities.enforcesPublicationLimits {
                processor.routeBudget = try validatedRouteBudget()
            }
            lastWill = try makeTransportLastWill()
        } catch {
            return error
        }
        hasStarted = true
        transition(to: .starting)
        transportEpoch &+= 1
        let epoch = transportEpoch
        installTransportIngress(epoch: epoch)
        installOutboundPump()
        do {
            await transport.setDiagnostics(transportDiagnostics)
            if let transport = transport as? any RuntimePacedTransport {
                await transport.setReceiveRoom { [transportIngressRelay] in transportIngressRelay.room }
            }
            if let transport = transport as? any RuntimeBrieflyWaitingTransport {
                await transport.setIngressFullCheck { [transportIngressRelay] in transportIngressRelay.isFull }
            }
            await installLinkHandler()
            await installLiveliness()
            await installTransportCallbacks(epoch: epoch)
            // A stop may have advanced the epoch while the callbacks were
            // installed. Starting now would open a connection after the host
            // already stopped.
            guard state == .starting, transportEpoch == epoch else {
                return .runtime(code: .notStarted, reason: "runtime start was superseded before the transport started")
            }
            try await transport.start(
                receive: transportReceiveHandler(),
                lastWill: lastWill
            )
            guard state == .starting, transportEpoch == epoch else {
                await transport.stop()
                return .runtime(code: .notStarted, reason: "runtime start was superseded by another lifecycle transition")
            }
            try await transport.activateProfileInterest(namespace: definition.namespace)
            guard state == .starting, transportEpoch == epoch else {
                await transport.stop()
                return .runtime(
                    code: .notStarted,
                    reason: "runtime start was superseded while activating profile interest"
                )
            }
            if presencePolicy == .enabled {
                try await announceRuntimePresence(epoch: epoch, nowMS: presenceClock.nowMS())
            } else {
                try await publishLifecycleAdvertisement(epoch: epoch, nowMS: monotonicNowMS())
                try await publishIoAdvertisements(epoch: epoch, nowMS: monotonicNowMS())
            }
            guard state == .starting, transportEpoch == epoch else {
                // The shutdown still withdraws what this attempt advertised.
                await stop()
                return .runtime(code: .notStarted, reason: "runtime start was superseded during advertisement")
            }
            try requireUsableSession()
            transition(to: .running)
            startTransportIngressPump(epoch: epoch)
            if presencePolicy == .enabled {
                startPresenceTimer(nowMS: presenceClock.nowMS())
            }
            // A stop changes the state before it stops the modules.
            guard await startRuntimeModules(), ![.stopping, .stopped, .closed].contains(state) else {
                return .runtime(code: .notStarted, reason: "runtime start was superseded while its modules started")
            }
            return nil
        } catch {
            // A concurrent stop/close may have advanced the epoch while the
            // transport was suspended. Preserve that terminal transition
            // instead of resurrecting the runtime as failed.
            let unusable = error as? RuntimeUnusableSession
            let detail = unusable?.detail ?? runtimeErrorDetail(error)
            let code = unusable?.code ?? .brokerUnavailable
            if state == .starting, transportEpoch == epoch {
                failRuntime(
                    code: code,
                    detail: detail,
                    diagnostic: .transportFailed,
                    observation: .transportFailure(RuntimeTransportObservation(code: code, detail: detail))
                )
            }
            if let axolotyError = error as? AxolotyError, case .invalidConfiguration = axolotyError {
                return axolotyError
            }
            return .runtime(code: code, reason: detail)
        }
    }

    func stop() async {
        if let stopTask {
            await stopTask.value
            return
        }
        guard state == .running || state == .starting || state == .reconnecting || state == .failed else { return }
        let wasRunning = state == .running
        transportEpoch &+= 1
        let epoch = transportEpoch
        transportCallbackEpoch = nil
        transition(to: .stopping)
        endAllScopes(detail: "request cancelled by shutdown")
        presenceTask?.cancel()
        cancelIngressPump()
        // Stop and close callers share a teardown task that outlives any
        // caller's cancellation.
        let task = Task { await performStop(epoch: epoch, wasRunning: wasRunning) }
        stopTask = task
        await task.value
    }

    private func performStop(epoch: UInt64, wasRunning: Bool) async {
        let deadline = Task { [shutdownDeadline] in
            try? await Task.sleep(for: shutdownDeadline)
            if !Task.isCancelled { await closeTransportAtShutdownDeadline() }
        }
        await stopPresenceTimer(epoch: epoch)
        await cancelAndDrainIngressPump()
        await stopRuntimeModules(allowPublications: wasRunning)
        await cancelAndDrainHandlers()
        typedIoState.clearTransportState()
        finishIoObservers()
        finishOutboundPump()
        await joinOutboundPump(epoch: epoch)
        if wasRunning { await sendOfflineOperations(epoch: epoch) }
        await lifecycleEffectFinished()
        do {
            try await withdrawApplicationPresence(epoch: epoch)
            try await withdrawIoEndpoints(epoch: epoch)
            try await publishLifecycleDeadvertisement(epoch: epoch, nowMS: monotonicNowMS())
        } catch {
            if !shutdownDeadlinePassed { emitTransportFailure(error) }
        }
        if !shutdownDeadlinePassed {
            do {
                try await transport.deactivateProfileInterest(namespace: definition.namespace)
            } catch {
                if !shutdownDeadlinePassed { emitTransportFailure(error) }
            }
        }
        deadline.cancel()
        await deadline.value
        if !shutdownDeadlinePassed { await transport.stop() }
        let unsent = outboundQueued + offlineOperations.count
        if shutdownDeadlinePassed || unsent > 0 {
            emit(.init(kind: .transportFailed, detail: "stop closed the transport with \(unsent) accepted messages unsent"))
        }
        transportExternalRoutes.removeAll()
        offlineOperations.removeAll()
        pendingOutboundEffects.removeAll()
        outboundQueued = 0
        pendingReleases = 0
        pendingReservedReplies = 0
        localPresence.removeAll()
        peerLeases.removeAll()
        if definition.capacities.hosted != nil {
            for registration in eventRegistrations { registration.continuation.finish() }
            eventContinuation.finish()
        }
        for id in pendingRequestCapabilities.keys { _ = processor.cancel(correlationID: id) }
        recordPendingCancellations(detail: "request cancelled by shutdown")
        presenceExpiryContinuation.finish()
        finishLinks()
        transition(to: .stopped)
        signalTermination()
        stopTask = nil
    }

    /// Sends what a finished reconnect could not yet move to the outbound queue.
    private func sendOfflineOperations(epoch: UInt64) async {
        // A send that failed before the shutdown keeps its place in the queue.
        while !offlineOperations.isEmpty, pendingOutboundEffects.isEmpty, !shutdownDeadlinePassed {
            installOutboundPump()
            flushOfflineOperations(nowMS: monotonicNowMS(), duringShutdown: true)
            finishOutboundPump()
            await joinOutboundPump(epoch: epoch)
        }
    }

    /// Closing the transport fails the send that holds up the shutdown.
    private func closeTransportAtShutdownDeadline() async {
        shutdownDeadlinePassed = true
        finishOutboundPump(cancel: true)
        await transport.stop()
    }

    func close() async {
        await stop()
        guard state != .closed else { return }
        transition(to: .closed)
        signalTermination()
        finishIoObservers()
        finishLinks()
        for registration in eventRegistrations {
            registration.continuation.finish()
        }
        eventContinuation.finish()
        diagnosticContinuation.finish()
        presenceExpiryContinuation.finish()
    }

    func reconnect(cause: RuntimeReconnectCause = .requested) async {
        guard !Task.isCancelled, state == .running || state == .reconnecting else { return }
        reconnectsInFlight += 1
        defer { reconnectsInFlight -= 1 }
        transition(to: .reconnecting)
        softRecoveryEpoch = nil
        transportEpoch &+= 1
        let epoch = transportEpoch
        transportCallbackEpoch = nil
        sessionLost = false
        suspendTransport(cause)
        var attemptedStart = false
        do {
            await stopPresenceTimer(epoch: epoch)
            guard reconnectAttemptIsCurrent(epoch) else { return }
            // The cancelled pumps still own the old epoch's queue heads.
            // Join and prune them before cancellation or a failed will can exit.
            await cancelAndDrainIngressPump()
            guard reconnectAttemptIsCurrent(epoch) else { return }
            await joinOutboundPump(epoch: epoch)
            guard reconnectAttemptIsCurrent(epoch) else { return }
            try Task.checkCancellation()
            let lastWill = try makeTransportLastWill()
            // A broker-side close can race this explicit reconnect.  The
            // binding may therefore already have lost its subscription
            // session; deactivation is best-effort in that path and fresh
            // profile-interest activation below is authoritative.
            try? await transport.deactivateProfileInterest(namespace: definition.namespace)
            guard reconnectAttemptIsCurrent(epoch) else { return }
            try Task.checkCancellation()
            await transport.stop()
            guard reconnectAttemptIsCurrent(epoch) else { return }
            try Task.checkCancellation()
            transportExternalRoutes.removeAll()
            installTransportIngress(epoch: epoch)
            installOutboundPump()
            await installTransportCallbacks(epoch: epoch)
            // A stop or a newer lifecycle transition may have advanced the
            // epoch while the callbacks were installed. Starting the transport
            // here would then open a connection the host already stopped.
            guard reconnectAttemptIsCurrent(epoch) else { return }
            try Task.checkCancellation()
            attemptedStart = true
            try await transport.start(
                receive: transportReceiveHandler(),
                lastWill: lastWill
            )
            guard reconnectAttemptIsCurrent(epoch) else { return }
            try Task.checkCancellation()
            try await finishTransportRecovery(
                epoch: epoch,
                activateProfileInterest: true,
                cause: cause
            )
            try Task.checkCancellation()
        } catch {
            guard reconnectAttemptIsCurrent(epoch) else { return }
            // A failed start may already own a connection. Disarm its pumps
            // and callbacks before stopping it so a late frame or notification
            // cannot turn a retryable failure into a terminal one.
            cancelIngressPump()
            finishOutboundPump(cancel: true)
            transportCallbackEpoch = nil
            if !Task.isCancelled { reportFailedReconnect(error) }
            if attemptedStart { await transport.stop() }
        }
    }

    /// Whether a reconnect attempt or a transport recovery is in progress.
    var isRestoringSession: Bool { reconnectsInFlight > 0 || softRecoveryEpoch != nil }

    /// Whether this reconnect attempt still owns the lifecycle and transport.
    func reconnectAttemptIsCurrent(_ epoch: UInt64) -> Bool {
        state == .reconnecting && transportEpoch == epoch
    }

    func suspendTransport(_ cause: RuntimeReconnectCause) {
        presenceTask?.cancel()
        absentHosts.removeAll()
        if presencePolicy == .enabled {
            processor.suspendPresence()
        } else {
            processor.resetTransport()
        }
        resetTransportPresence()
        endRequestScopes(detail: "request cancelled by transport reset")
        recordPendingCancellations(detail: "request cancelled by transport reset")
        clearIoTransportState()
        recordReconnectStart(cause)
        cancelIngressPump()
        finishOutboundPump(cancel: true)
    }

    private func installTransportCallbacks(epoch: UInt64) async {
        guard epoch == transportEpoch else { return }
        await transport.setFailureHandler { [weak self, transportNotices] failure in
            guard transportNotices.append(.lost(failure, callbackEpoch: epoch)) else { return }
            Task { await self?.handleOldestTransportNotice() }
        }
        guard epoch == transportEpoch else { return }
        await transport.setRecoveryHandler { [weak self, transportNotices] in
            guard transportNotices.append(.recovered(callbackEpoch: epoch)) else { return }
            Task { await self?.handleOldestTransportNotice() }
        }
        guard epoch == transportEpoch else { return }
        transportCallbackEpoch = epoch
    }

    /// Handles the notice that has waited longest, unless its epoch is over.
    ///
    /// Each handler changes the state before it first suspends. A later notice
    /// can then run while an earlier handler still waits, so a second loss
    /// reaches a running recovery.
    func handleOldestTransportNotice() async {
        switch transportNotices.takeOldest() {
        case .lost(let failure, let callbackEpoch)?:
            guard transportCallbackEpoch == callbackEpoch else { return }
            await transportFailed(failure)
        case .recovered(let callbackEpoch)?:
            guard transportCallbackEpoch == callbackEpoch else { return }
            await transportRecovered()
        case .sendFailed(let failure, let epoch)?:
            guard transportEpoch == epoch else { return }
            await transportFailed(failure)
        case nil:
            return
        }
    }

    private func finishTransportRecovery(
        epoch: UInt64,
        activateProfileInterest: Bool,
        cause: RuntimeReconnectCause
    ) async throws {
        guard !Task.isCancelled, reconnectAttemptIsCurrent(epoch) else { return }
        if activateProfileInterest {
            try await transport.activateProfileInterest(namespace: definition.namespace)
            guard !Task.isCancelled, reconnectAttemptIsCurrent(epoch) else { return }
        }
        let presenceReadyMS = presencePolicy == .enabled ? presenceClock.nowMS() : nil
        if let presenceReadyMS {
            try await announceRuntimePresence(epoch: epoch, nowMS: presenceReadyMS)
        } else {
            try await publishLifecycleAdvertisement(epoch: epoch, nowMS: monotonicNowMS())
            guard !Task.isCancelled, reconnectAttemptIsCurrent(epoch) else { return }
            try await publishIoAdvertisements(epoch: epoch, nowMS: monotonicNowMS())
        }
        guard !Task.isCancelled, reconnectAttemptIsCurrent(epoch) else { return }
        try requireUsableSession()
        if softRecoveryEpoch == epoch, recoveredDuringSoftRecovery {
            // The session was lost and recovered while this attempt announced
            // the local objects, so peers may have missed them.
            throw RuntimeUnusableSession(
                code: .brokerUnavailable, detail: "the transport lost its session again during the recovery"
            )
        }
        // The modules start below. A recovery during that time needs a new attempt.
        softRecoveryEpoch = nil
        if let presenceReadyMS { resumePresence(nowMS: presenceReadyMS) }
        transition(to: .running)
        startTransportIngressPump(epoch: epoch)
        emitReconnectCompletion(cause: cause)
        // Replay effects that were accepted before failure ahead of work
        // accepted while reconnecting, preserving publication order.
        replayQueuedOutboundEffects()
        flushOfflineOperations(nowMS: monotonicNowMS())
        servePublicationWaiters()
        if let presenceReadyMS { startPresenceTimer(nowMS: presenceReadyMS) }
        await startRuntimeModules(restarting: true)
    }

    func transportRecovered() async {
        // Without a loss there is nothing to recover.
        guard state == .reconnecting else { return }
        sessionLost = false
        guard softRecoveryEpoch == nil else {
            recoveredDuringSoftRecovery = true
            return
        }
        recoveredDuringSoftRecovery = false
        // The recovered session can supersede an explicit reconnect. Its
        // pumps and timer must belong to a distinct epoch.
        transportEpoch &+= 1
        let epoch = transportEpoch
        softRecoveryEpoch = epoch
        defer { if softRecoveryEpoch == epoch { softRecoveryEpoch = nil } }
        // An earlier attempt may have advertised the local objects already.
        if presencePolicy == .disabled { processor.resetTransport() }
        finishOutboundPump(cancel: true)
        await stopPresenceTimer(epoch: epoch)
        guard reconnectAttemptIsCurrent(epoch) else { return }
        await cancelAndDrainIngressPump()
        guard reconnectAttemptIsCurrent(epoch) else { return }
        await joinOutboundPump(epoch: epoch)
        guard reconnectAttemptIsCurrent(epoch) else { return }
        installTransportIngress(epoch: epoch)
        installOutboundPump()
        do {
            await releaseRetainedExternalRoutes(epoch: epoch)
            try await finishTransportRecovery(
                epoch: epoch,
                activateProfileInterest: false,
                cause: pendingReconnectCause
            )
        } catch {
            guard reconnectAttemptIsCurrent(epoch) else { return }
            // The binding still owns this session and can signal recovery
            // again. Shut down only the pumps installed for this attempt.
            cancelIngressPump()
            finishOutboundPump(cancel: true)
            reportFailedReconnect(error)
            // The transport signals each recovery once, so the one that this
            // attempt did not use must start the next attempt.
            guard recoveredDuringSoftRecovery, !sessionLost else { return }
            softRecoveryEpoch = nil
            await transportRecovered()
        }
    }

    /// Reports a failed reconnect attempt, unless a lost connection or a full
    /// ingress queue caused it. Those already have their own diagnostic.
    private func reportFailedReconnect(_ error: any Error) {
        guard !sessionLost, !(error is RuntimeUnusableSession) else { return }
        diagnosticsSnapshotValue.transportFailures += 1
        emitTransportFailure(error)
    }

    /// Releases exact external routes that a soft-recovered transport still
    /// holds after `processor.resetTransport()` forgot their associations.
    ///
    /// Without this, each recovery episode would leave one subscription (or
    /// reference) per active route behind, and repeated recoveries would
    /// exhaust the transport's bounded external-route table.
    private func releaseRetainedExternalRoutes(epoch: UInt64) async {
        while reconnectAttemptIsCurrent(epoch), let transition = transportExternalRoutes.last {
            await releaseExternalRoute(transition, epoch: epoch)
        }
    }

    /// Applies one lifecycle transition and records owned observation state.
    func transition(to next: RuntimeLifecycleState) {
        let previous = state
        guard previous != next else { return }
        state = next
        if !orderedReaders.isEmpty { transitionOrderedReaders(to: next) }
        reportStateToReaders()
        let observation = RuntimeLifecycleObservation(
            from: previous,
            to: next,
            transportEpoch: transportEpoch
        )
        diagnosticsSnapshotValue.lifecycle = observation
        updateAutomaticReconnect()
        scheduleLinkRepetition()
        // A reconnect opens the offline queue, and a stop refuses all of them. A
        // running runtime first sends what it accepted before.
        if next != .running { servePublicationWaiters() }
    }

    private func recordReconnectStart(_ cause: RuntimeReconnectCause) {
        diagnosticsSnapshotValue.reconnects += 1
        pendingReconnectCause = cause
        diagnosticsSnapshotValue.lastReconnect = RuntimeReconnectObservation(
            cause: cause,
            attempt: UInt64(diagnosticsSnapshotValue.reconnects),
            transportEpoch: transportEpoch
        )
    }

    private func emitReconnectCompletion(cause: RuntimeReconnectCause) {
        let observation = RuntimeReconnectObservation(
            cause: cause,
            attempt: UInt64(diagnosticsSnapshotValue.reconnects),
            transportEpoch: transportEpoch
        )
        diagnosticsSnapshotValue.lastReconnect = observation
        emit(RuntimeDiagnostic(
            kind: .reconnected,
            detail: "transport reconnected",
            sequence: 0,
            timestampMS: 0,
            observation: .reconnect(observation)
        ))
    }

    func lifecycleState() -> RuntimeLifecycleState { state }

    /// Waits for the executor to reach a terminal lifecycle state.
    ///
    /// The waiter is owned by this actor so ``stop()`` and failure teardown
    /// wake ``run()`` without a polling task or a second lifecycle owner.
    func waitForTermination() async -> RuntimeLifecycleState {
        if let terminalState = terminationState() {
            return terminalState
        }
        lastTerminationWaiterID &+= 1
        let id = lastTerminationWaiterID
        return await withTaskCancellationHandler(operation: {
            await withCheckedContinuation { continuation in
                if let terminalState = self.terminationState() {
                    continuation.resume(returning: terminalState)
                } else {
                    self.terminationWaiters[id] = continuation
                }
            }
        }, onCancel: {
            Task { [weak self] in
                await self?.cancelTerminationWaiter(id)
            }
        })
    }

    func terminationState() -> RuntimeLifecycleState? {
        switch state {
        case .failed, .stopped, .closed: return state
        case .starting, .running, .reconnecting, .stopping: return nil
        }
    }

    func signalTermination() {
        guard let terminalState = terminationState() else { return }
        let waiters = terminationWaiters
        terminationWaiters.removeAll()
        for waiter in waiters.values { waiter.resume(returning: terminalState) }
    }

    private func cancelTerminationWaiter(_ id: UInt64) {
        terminationWaiters.removeValue(forKey: id)?.resume(returning: state)
    }

    func runtimeState() -> RuntimeState {
        switch state {
        case .stopped: return hasStarted ? .stopped : .initialized
        case .starting: return .starting
        case .running: return .running
        case .reconnecting: return .reconnecting
        case .stopping: return .stopping
        case .failed: return .failed
        case .closed: return .closed
        }
    }

    func events() -> AsyncStream<RuntimeEvent> { eventStream() }
}
