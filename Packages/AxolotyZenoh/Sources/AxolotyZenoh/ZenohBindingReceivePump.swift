// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

#if Zenoh || !AXOLOTY_ROOT_PACKAGE
@_spi(AxolotyRuntimeAdapter) import Axoloty
import AxolotyWire
import AxolotyZenohCore

struct ZenohReceiveDrain {
    let callback: (@Sendable (RuntimeInboundFrame) -> Void)?
    let frames: [RuntimeInboundFrame]
    let failure: RuntimeTransportFailure?
    let recovered: Bool
    let isActive: Bool
    let hasMoreQueuedWork: Bool
    /// Whether the step ended because the runtime has no more room.
    var isWaitingForRoom = false
    /// Whether the session has been without links for so long that a new one helps.
    var needsNewSession = false
}

private enum ZenohSubscriptionPollStep {
    case empty
    case frame(RuntimeInboundFrame, payloadBytes: Int)
    case continuePolling
    case failure(RuntimeTransportFailure)
}

@_spi(AxolotyRuntimeAdapter)
extension ZenohBinding: RuntimePacedTransport {
    /// Stores the function that reports the free room of the runtime.
    ///
    /// - Parameter room: Returns how many more frames the runtime takes now.
    public func setReceiveRoom(_ room: @escaping @Sendable () -> Int) async {
        stateLock.withLock { receiveRoom = room }
    }
}

extension ZenohBinding {
    /// Performs one deterministic bounded receive-pump tick.
    ///
    /// Tests use this seam to drain queued frames without waiting for the
    /// scheduled 10 ms pump interval.
    @discardableResult
    func drainReceiveQueues() -> Bool {
        drainReceiveQueuesStep().isActive
    }

    func drainReceiveQueuesStep() -> ZenohReceiveDrain {
        let outcome = stateLock.withLock { drainReceiveQueuesLocked() }
        guard let callback = outcome.callback else { return outcome }
        defer {
            if !outcome.frames.isEmpty {
                stateLock.withLock {
                    pollBatchFrames = 0
                    pollBatchBytes = 0
                }
            }
        }
        for frame in outcome.frames {
            callback(frame)
        }
        if let failure = outcome.failure {
            reportFailure(failure)
        }
        if outcome.recovered { reportRecovery() }
        return outcome
    }

    func startReceivePumpLocked() {
        let pumpInterval = receivePumpIntervalNanoseconds
        receivePump = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(nanoseconds: pumpInterval)
                } catch {
                    return
                }
                while !Task.isCancelled {
                    guard let self else { return }
                    let step = self.drainReceiveQueuesStep()
                    guard step.isActive else { return }
                    if step.needsNewSession { await self.openNewSession() }
                    guard step.hasMoreQueuedWork else { break }
                    if step.isWaitingForRoom {
                        try? await Task.sleep(nanoseconds: ZenohBindingSupport.receivePumpPacingNanoseconds)
                    } else {
                        await Task.yield()
                    }
                }
            }
        }
    }

    private func drainReceiveQueuesLocked() -> ZenohReceiveDrain {
        guard started, !stopping, let callback = receive else {
            return ZenohReceiveDrain(
                callback: nil, frames: [], failure: nil,
                recovered: false, isActive: false, hasMoreQueuedWork: false
            )
        }
        let subscriptions = isWithoutSession
            ? [] : profileSubscriptions + externalSubscriptions.map(\.subscription)
        let routeState = ZenohInboundRouteState(
            activeNamespace: activeNamespace,
            externalRoutes: externalSubscriptions.map(\.route),
            maximumProfileKeyLength: configuration.maximumProfileKeyBytes
        )
        var frames: [RuntimeInboundFrame] = []
        var storage = ZenohFrameStorage()
        let connectivity = pollRouterConnectivityLocked()
        pollLinksLocked()
        pollLivelinessLocked()
        var failure = connectivity.failure
        var isActive = true
        var batchBytes = 0
        var hasMoreQueuedWork = false
        let batchByteLimit = pollBatchByteLimit
        let room = receiveRoom?() ?? .max
        var isWaitingForRoom = false

        if !subscriptions.isEmpty {
            let startCursor = nextSubscriptionCursor % subscriptions.count
            var activeFlags = Array(repeating: true, count: subscriptions.count)
            var nextCursor = startCursor

            drainLoop: for _ in 0..<ZenohBindingSupport.receivePumpDrainLimit {
                var madeProgress = false
                for offset in 0..<subscriptions.count {
                    let index = (startCursor + offset) % subscriptions.count
                    guard activeFlags[index] else { continue }
                    if frames.count >= room {
                        hasMoreQueuedWork = true
                        isWaitingForRoom = true
                        nextCursor = index
                        break drainLoop
                    }
                    if !frames.isEmpty, batchBytes >= batchByteLimit {
                        hasMoreQueuedWork = true
                        nextCursor = index
                        break drainLoop
                    }
                    switch pollSingleEvent(
                        subscriptions[index],
                        routeState: routeState,
                        storage: &storage
                    ) {
                    case .empty:
                        activeFlags[index] = false
                    case .continuePolling:
                        madeProgress = true
                        nextCursor = (index + 1) % subscriptions.count
                    case let .frame(inbound, payloadBytes):
                        madeProgress = true
                        frames.append(inbound)
                        batchBytes += payloadBytes
                        nextCursor = (index + 1) % subscriptions.count
                    case let .failure(pollFailure):
                        failure = pollFailure
                        isActive = false
                        break drainLoop
                    }
                }
                if !madeProgress { break }
            }
            nextSubscriptionCursor = nextCursor
            if !hasMoreQueuedWork, isActive, activeFlags.contains(true) {
                hasMoreQueuedWork = true
            }
        }

        if let stats = session.memoryStats() {
            peakReadySampleFrames = max(peakReadySampleFrames, stats.peakReadySampleCount)
            peakReadySampleBytes = max(peakReadySampleBytes, stats.peakReadySampleBytes)
        }
        pollBatchFrames = frames.count
        pollBatchBytes = batchBytes
        peakPollBatchFrames = max(peakPollBatchFrames, frames.count)
        peakPollBatchBytes = max(peakPollBatchBytes, batchBytes)

        return ZenohReceiveDrain(
            callback: callback,
            frames: frames,
            failure: failure,
            // A failed poll ends the loop. The session then receives nothing,
            // so the return of the router is not a recovery.
            recovered: isActive && connectivity.recovered,
            isActive: isActive,
            hasMoreQueuedWork: hasMoreQueuedWork,
            isWaitingForRoom: isWaitingForRoom,
            needsNewSession: isActive && !hasMoreQueuedWork && needsNewSessionLocked()
        )
    }

    private func pollRouterConnectivityLocked() -> (failure: RuntimeTransportFailure?, recovered: Bool) {
        // Peer mode has no router. Router presence is not a connectivity signal,
        // so peer churn never produces a synthesized transport failure. Concrete
        // operation failures still surface through their own result mapping.
        guard configuration.mode == .client else { return (nil, false) }
        countLostRoutersLocked()
        switch session.connectedRouterCount() {
        case let .count(count) where count > 0:
            isRouterAway = false
            let recovered = routerLossReported
            hasObservedRouter = true
            routerLossBeganAtNanoseconds = nil
            routerLossReported = false
            return (nil, recovered)
        case .count, .failure:
            return observeRouterAbsence()
        }
    }

    private func observeRouterAbsence() -> (failure: RuntimeTransportFailure?, recovered: Bool) {
        guard hasObservedRouter else { return (nil, false) }
        let now = monotonicNowNanoseconds()
        if let began = routerLossBeganAtNanoseconds {
            guard !routerLossReported, now &- began >= routerLossDebounceNanoseconds else {
                return (nil, false)
            }
        } else {
            routerLossBeganAtNanoseconds = now
            return (nil, false)
        }
        routerLossReported = true
        awaitsReplacedRouter = false
        recordPossibleLossLocked()
        return (
            RuntimeTransportFailure(
                code: .brokerUnavailable,
                detail: Self.routerLossFailureDetail
            ),
            false
        )
    }

    private func pollSingleEvent(
        _ subscription: Int,
        routeState: ZenohInboundRouteState,
        storage: inout ZenohFrameStorage
    ) -> ZenohSubscriptionPollStep {
        switch session.poll(subscription, into: &storage) {
        case let .frame(frame):
            guard frame.keyLength <= configuration.receiveKeyCapacity,
                  frame.payloadLength <= configuration.receivePayloadCapacity else {
                storage.release()
                diagnostics?.recordOversizedSample()
                return .continuePolling
            }
            if let inbound = takeFrame(frame, from: &storage, routeState: routeState) {
                diagnostics?.recordReceivedFrame()
                return .frame(inbound, payloadBytes: frame.payloadLength)
            } else {
                diagnostics?.recordReceiveDrop()
                return .continuePolling
            }
        case .result(.queueEmpty):
            return .empty
        case .result(.queueFull):
            // The application would not notice the gap. A lost connection makes
            // it start again from a known state.
            diagnostics?.recordReceiveDrop()
            return .failure(RuntimeTransportFailure(
                code: .capacityExceeded, detail: ZenohBindingSupport.receiveOverflowDetail
            ))
        case .result(.frameTooLarge):
            diagnostics?.recordOversizedSample()
            return .continuePolling
        case .result(.damagedFrame):
            // Not a failure: a wrong checksum from one peer must not end the session.
            diagnostics?.recordReceiveDrop()
            return .continuePolling
        case .result(.unsupportedEncoding):
            // Advisory Zenoh `Encoding` divergence: the frame was already
            // delivered, so this is a diagnostic and not a receive drop.
            return .continuePolling
        case let .result(result):
            return .failure(ZenohBindingSupport.failure(for: ZenohBindingSupport.error(
                for: result,
                operation: "Zenoh receive poll"
            )))
        }
    }

    private func takeFrame(
        _ frame: ZenohFrame,
        from storage: inout ZenohFrameStorage,
        routeState: ZenohInboundRouteState
    ) -> RuntimeInboundFrame? {
        let key = storage.withKeyBytes { $0.ownedBytes() }
        let payload = storage.takePayloadBytes()
        guard frame.keyLength == key.count, frame.payloadLength == payload.count else { return nil }
        return ZenohBindingSupport.inboundFrame(
            routeBytes: key,
            payload: payload,
            nowMS: clock(),
            routeState: routeState
        )
    }
}
#endif
