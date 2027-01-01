// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire

/// Test seams around the start that ``AxolotyRuntime/withRunning(reconnect:_:)`` performs.
struct RuntimeStartHooks: Sendable {
    var beforeStart: @Sendable () -> Void = {}
    var afterStart: @Sendable () -> Void = {}
    var reconnectTiming = RuntimeReconnectTiming()
}

/// What ``AxolotyRuntime/withRunning(reconnect:_:)`` waits for.
private enum RunningEvent<Value: Sendable>: Sendable {
    case body(Result<Value, any Error>)
    case terminated
}

extension AxolotyRuntime {
    /// Starts the runtime, runs `body`, and closes the runtime on every exit.
    ///
    /// This call owns a runtime that was never started. It closes that runtime
    /// on every exit, including a start failure and a cancellation.
    ///
    /// If the runtime fails terminally first, this cancels `body`, waits for it,
    /// and throws the runtime failure. Cancelling the caller cancels `body`, and
    /// close still completes. `body` must cooperate with cancellation: like
    /// ``stop()`` with a handler, this call waits for it.
    ///
    /// A runtime that another owner started, stopped or closed is left
    /// untouched and the start failure is thrown.
    ///
    /// When the runtime loses its connection, `reconnect` decides who restores
    /// it. `body` keeps running meanwhile. One-way publications are queued up to
    /// the runtime's dispatch capacity. Open requests end with
    /// ``RuntimeRequestError/disconnected`` and are never sent again. A
    /// transport that reports its own recovery gets about 10 seconds for it
    /// before the first attempt. Attempts continue until one succeeds or `body`
    /// ends. If an attempt is still connecting when `body` ends, this call waits
    /// until the transport gives it up.
    ///
    /// ``start(reconnect:)`` applies the same policy without a `body`. After
    /// ``start()`` or ``run()`` the application must call ``reconnect()``.
    ///
    /// - Parameters:
    ///   - reconnect: What to do when the connection is lost.
    ///   - body: The work to run while this call owns the runtime.
    /// - Returns: The value `body` returns.
    /// - Throws: The start failure, which includes a first connection that
    ///   fails, the terminal runtime failure, the error from `body`, or
    ///   `CancellationError` when the caller is cancelled before `body` starts.
    public func withRunning<Value: Sendable>(
        reconnect: RuntimeReconnectPolicy = .backoff(),
        _ body: @escaping @Sendable (AxolotyRuntime) async throws -> Value
    ) async throws -> Value {
        try await withRunning(reconnect: reconnect, hooks: RuntimeStartHooks(), body)
    }

    func withRunning<Value: Sendable>(
        reconnect: RuntimeReconnectPolicy = .backoff(),
        hooks: RuntimeStartHooks,
        _ body: @escaping @Sendable (AxolotyRuntime) async throws -> Value
    ) async throws -> Value {
        let claim = RuntimeStartClaim()
        let automatic = RuntimeAutomaticReconnect(policy: reconnect, timing: hooks.reconnectTiming)
        let failure = await withTaskCancellationHandler(operation: {
            hooks.beforeStart()
            return await executor.startClaiming(claim, reconnect: automatic)
        }, onCancel: {
            // Never stop a runtime that this call does not own.
            guard claim.isClaimed else { return }
            Task { await self.stop() }
        })
        guard claim.isClaimed else {
            try Task.checkCancellation()
            throw failure ?? .runtime(code: .notStarted, reason: "runtime belongs to another owner")
        }
        hooks.afterStart()
        let outcome: Result<Value, any Error>
        if Task.isCancelled {
            outcome = .failure(CancellationError())
        } else if let failure {
            outcome = .failure(failure)
        } else {
            outcome = await runBody(body)
        }
        await close()
        return try outcome.get()
    }

    private func runBody<Value: Sendable>(
        _ body: @escaping @Sendable (AxolotyRuntime) async throws -> Value
    ) async -> Result<Value, any Error> {
        return await withTaskGroup(of: RunningEvent<Value>.self) { group in
            group.addTask {
                do {
                    return .body(.success(try await body(self)))
                } catch {
                    return .body(.failure(error))
                }
            }
            group.addTask {
                _ = await self.executor.waitForTermination()
                return .terminated
            }
            var result: Result<Value, any Error>?
            var failure: AxolotyError?
            while result == nil, let event = await group.next() {
                if case .body(let value) = event { result = value }
                if failure == nil, let terminal = await executor.terminalFailure() {
                    failure = .runtime(code: terminal.0, reason: terminal.1)
                    group.cancelAll()
                }
            }
            group.cancelAll()
            if let failure { return .failure(failure) }
            // The body task always reports, so the loop cannot end without it.
            return result ?? .failure(CancellationError())
        }
    }

    /// Publishes one request and returns the first accepted reply.
    ///
    /// A reply that the request cannot decode reaches `accepts` as a failure;
    /// accepting it throws ``RuntimeRequestError/replyFailed(_:_:)``. The raw
    /// ``RuntimeScopedRequest`` factories do not decode, so a Return that carries
    /// a remote error is a successful value here; inspect the bytes. Submission
    /// means local admission only, never remote execution.
    ///
    /// The default accepts the first reply, also a failed one. Every provider of
    /// a Call can answer, so filter in `accepts` when there are several.
    ///
    /// - Parameters:
    ///   - request: The request to publish.
    ///   - accepts: Selects the reply. Runs on the caller's isolation.
    ///   - deadline: When to stop waiting.
    ///   - isolation: The caller's isolation.
    /// - Returns: The accepted value and its context.
    /// - Throws: ``RuntimeRequestError``.
    public func first<Reply: Sendable>(
        _ request: RuntimeScopedRequest<Reply>,
        accepting accepts: (RuntimeTypedEvent<Reply>) -> Bool = { _ in true },
        deadline: ContinuousClock.Instant,
        isolation: isolated (any Actor)? = #isolation
    ) async throws(RuntimeRequestError) -> (value: Reply, context: RuntimeEventContext) {
        var winner: RuntimeTypedEvent<Reply>?
        let outcome = try await drain(request, limit: 1, deadline: deadline, isolation: isolation) { event in
            guard accepts(event) else { return false }
            winner = event
            return true
        }
        if let winner {
            switch winner.result {
            case .success(let value): return (value, winner.context)
            case .failure(let failure): throw .replyFailed(failure, winner.context)
            }
        }
        switch outcome.completion {
        case .deadlineExpired: throw .deadlineExpired
        case .disconnected: throw .disconnected
        case .cancelled, .limitReached: throw .cancelled
        }
    }

    /// Publishes one request and collects up to `limit` accepted replies.
    ///
    /// This throws only when nothing was submitted. After submission it always
    /// returns, with an explicit completion.
    ///
    /// - Parameters:
    ///   - request: The request to publish.
    ///   - limit: Replies to collect, `1...` the runtime's stream capacity.
    ///   - accepts: Selects replies. Runs on the caller's isolation.
    ///   - deadline: When to stop waiting.
    ///   - isolation: The caller's isolation.
    /// - Returns: The replies, the completion and the loss count.
    /// - Throws: ``RuntimeRequestError`` when nothing was submitted.
    public func collect<Reply: Sendable>(
        _ request: RuntimeScopedRequest<Reply>,
        limit: Int,
        accepting accepts: (RuntimeTypedEvent<Reply>) -> Bool = { _ in true },
        deadline: ContinuousClock.Instant,
        isolation: isolated (any Actor)? = #isolation
    ) async throws(RuntimeRequestError) -> RuntimeCollectedReplies<Reply> {
        var replies: [RuntimeTypedEvent<Reply>] = []
        let outcome = try await drain(request, limit: limit, deadline: deadline, isolation: isolation) { event in
            guard accepts(event) else { return false }
            replies.append(event)
            return replies.count == limit
        }
        return RuntimeCollectedReplies(
            replies: replies, completion: outcome.completion, droppedReplies: outcome.dropped
        )
    }

    /// Publishes one request and collects up to `limit` replies, one per key.
    ///
    /// A later reply with a known key replaces the earlier one in place and does
    /// not consume `limit`. A reply lost to a full buffer leaves its key absent,
    /// so check ``RuntimeCollectedReplies/droppedReplies`` before treating the
    /// keys as complete.
    ///
    /// - Parameters:
    ///   - request: The request to publish.
    ///   - limit: Distinct keys to collect, `1...` the runtime's stream capacity.
    ///   - key: Identifies replies that replace one another.
    ///   - accepts: Selects replies before `key` applies.
    ///   - deadline: When to stop waiting.
    ///   - isolation: The caller's isolation.
    /// - Returns: The replies, the completion and the loss count.
    /// - Throws: ``RuntimeRequestError`` when nothing was submitted.
    public func collect<Reply: Sendable, Key: Hashable>(
        _ request: RuntimeScopedRequest<Reply>,
        limit: Int,
        by key: (RuntimeTypedEvent<Reply>) -> Key,
        accepting accepts: (RuntimeTypedEvent<Reply>) -> Bool = { _ in true },
        deadline: ContinuousClock.Instant,
        isolation: isolated (any Actor)? = #isolation
    ) async throws(RuntimeRequestError) -> RuntimeCollectedReplies<Reply> {
        var replies: [RuntimeTypedEvent<Reply>] = []
        var positions: [Key: Int] = [:]
        let outcome = try await drain(request, limit: limit, deadline: deadline, isolation: isolation) { event in
            guard accepts(event) else { return false }
            let identity = key(event)
            if let position = positions[identity] {
                replies[position] = event
                return false
            }
            positions[identity] = replies.count
            replies.append(event)
            return replies.count == limit
        }
        return RuntimeCollectedReplies(
            replies: replies, completion: outcome.completion, droppedReplies: outcome.dropped
        )
    }

    /// Submits `request` and feeds replies to `consume` on the caller's task
    /// until it returns `true` or the scope ends.
    private func drain<Reply: Sendable>(
        _ request: RuntimeScopedRequest<Reply>,
        limit: Int,
        deadline: ContinuousClock.Instant,
        isolation: isolated (any Actor)?,
        consume: (RuntimeTypedEvent<Reply>) -> Bool
    ) async throws(RuntimeRequestError) -> (completion: RuntimeCollectionCompletion, dropped: Int) {
        let wire = executor.contractCodec
        // Encoding happens here, on the caller's task, never on the executor.
        let payload = try request.encode(wire)
        let handle = try await executor.attachRequestScope(
            request, payload: payload, limit: limit, deadline: deadline
        )
        var iterator = handle.stream.makeAsyncIterator()
        var satisfied = false
        while !satisfied, let value = await iterator.next(isolation: isolation) {
            // Both cancellations discard what is still queued.
            if Task.isCancelled || handle.status.end == .cancelled { break }
            satisfied = consume(RuntimeTypedEvent(context: value.context, result: request.decode(value.value, wire)))
        }
        await executor.endScope(handle.id, satisfied ? .completed : .cancelled)
        handle.sink.finish()
        let completion: RuntimeCollectionCompletion
        if satisfied {
            completion = .limitReached
        } else if Task.isCancelled {
            completion = .cancelled
        } else {
            switch handle.status.end {
            case .deadlineExpired: completion = .deadlineExpired
            case .disconnected: completion = .disconnected
            default: completion = .cancelled
            }
        }
        return (completion, handle.status.dropped)
    }

    /// Attaches a bounded event stream for the duration of `body`, then detaches it.
    ///
    /// The observation can be attached while the runtime is running or
    /// reconnecting and survives a reconnect. Stopping the runtime ends the
    /// stream; `body` can still read what is queued. It shares the runtime's
    /// event-stream capacity with streams registered on the builder.
    ///
    /// - Parameters:
    ///   - selector: The events to observe.
    ///   - sources: Whose events to observe.
    ///   - overflow: What happens when `body` falls behind.
    ///   - isolation: The caller's isolation.
    ///   - body: Reads the stream. The stream is finished when `body` returns.
    /// - Returns: The value `body` returns.
    /// - Throws: ``RuntimeObservationError``, `CancellationError` when the task
    ///   was already cancelled, or the error from `body`.
    public func observe<Value>(
        _ selector: RuntimeEventSelector,
        from sources: RuntimeObservationSources = .all,
        overflow: RuntimeObservationOverflow,
        isolation: isolated (any Actor)? = #isolation,
        _ body: (RuntimeEventStream) async throws -> Value
    ) async throws -> Value {
        try Task.checkCancellation()
        let handle = try await executor.attachObservationScope(selector, from: sources, overflow: overflow)
        let result: Result<Value, any Error>
        do {
            result = .success(try await body(RuntimeEventStream(stream: handle.stream, continuation: handle.sink)))
        } catch {
            result = .failure(error)
        }
        await executor.endScope(handle.id, .completed)
        handle.sink.finish()
        if handle.status.end == .overflowed {
            throw RuntimeObservationError.overflowed(capacity: overflow.capacity)
        }
        return try result.get()
    }
}
