// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire

// The executor owns handler supervision: registration matching, bounded
// concurrency, invocation lifecycle, and response publication.
extension ProtocolExecutor {
    func dispatchToHandler(_ action: OwnedProtocolAction, operation: String?, lease: RuntimeFrameLease?) {
        let registrations = definition.registrations.handlers
        guard let registrationIndex = RuntimeRequestMatching.registrationIndex(
            in: registrations, for: action, operation: operation, wire: contractCodec
        ) else {
            return
        }
        startHandler(registrationIndex, for: action, operation: operation, lease: lease)
    }

    private func startHandler(
        _ registrationIndex: Int, for action: OwnedProtocolAction, operation: String?, lease: RuntimeFrameLease?
    ) {
        let registration = definition.registrations.handlers[registrationIndex]
        // A reply that waits in the room for replies still holds its place. A
        // handler that could not reply must not run.
        let waitingReplies = isRequestCapability(action.capability) ? pendingReservedReplies : 0
        guard activeHandlers + waitingReplies < definition.capacities.handlersInFlight else {
            diagnosticsSnapshotValue.handlerSaturation += 1
            emitAdmission(
                .handlers,
                capacity: definition.capacities.handlersInFlight,
                detail: "handler supervision capacity is full"
            )
            return
        }
        guard handlerInFlight[registrationIndex, default: 0] < registration.maximumConcurrentInvocations else {
            diagnosticsSnapshotValue.handlerSaturation += 1
            emitAdmission(
                .handlers,
                capacity: registration.maximumConcurrentInvocations,
                detail: "handler registration concurrency is full"
            )
            return
        }
        activeHandlers += 1
        handlerInFlight[registrationIndex, default: 0] += 1
        let handlerID = nextHandlerID
        nextHandlerID &+= 1
        let invocation = RuntimeInvocation(
            action: action,
            operation: operation,
            registrationIndex: registrationIndex,
            handlerID: handlerID,
            codec: contractCodec
        )
        if eventContinuation.isAccepting {
            let eventLease = reserveEvent(bytes: lease?.count ?? 0)
            if eventBudget == nil || eventLease != nil {
                eventContinuation.yield(.invocation(invocation), lease: eventLease)
            }
        }
        let maximumPayloadBytes = definition.capacities.protocolMaximumPayloadBytes
        let task = Task { [weak self, outboundBudget] in
            defer { withExtendedLifetime(lease) {} }
            do {
                let result = try await registration.handler(invocation)
                if Task.isCancelled {
                    await self?.handlerCancelled(invocation)
                } else {
                    switch result.retained(in: outboundBudget, maximumPayloadBytes: maximumPayloadBytes) {
                    case .retained(let held):
                        await self?.complete(invocation: invocation, result: held, lease: lease)
                    case .invalid(let detail):
                        await self?.handlerFailed(detail, registrationIndex: registrationIndex)
                    case .budgetRejected(let rejection):
                        await self?.handlerResponseRejected(invocation, rejection: rejection)
                    }
                }
            } catch let failure as RuntimeCallHandlerFailure {
                await self?.callHandlerFailed(failure, invocation: invocation)
            } catch is CancellationError {
                await self?.handlerCancelled(invocation)
            } catch {
                await self?.handlerFailed(
                    runtimeErrorDetail(error),
                    registrationIndex: registrationIndex
                )
            }
            await self?.handlerTaskFinished(handlerID)
        }
        handlerTasks[handlerID] = task
    }

    private func handlerResponseRejected(_ invocation: RuntimeInvocation, rejection: RuntimeRetentionRejection) {
        handlerCancelled(invocation)
        recordOutboundPressure(rejection)
    }

    /// Publishes the result of a handler, on the handler's own task.
    ///
    /// - Parameter lease: The lease of the request, for the next responder.
    func complete(
        invocation: RuntimeInvocation, result held: RuntimeHeld<RuntimeHandlerResult>, lease: RuntimeFrameLease? = nil
    ) {
        activeHandlers = max(0, activeHandlers - 1)
        decrementHandler(registrationIndex: invocation.registrationIndex)
        let routingKey: ProtocolRoutingKey
        switch invocation.action {
        case .deliver(let value): routingKey = value.routingKey
        case .publish(let value): routingKey = value.routingKey
        case .associationChanged(let value): routingKey = value.delivery.routingKey
        case .externalRouteActivated, .externalRouteDeactivated: return
        }
        guard let correlation = routingKey.correlationID else { return }
        guard let responseCapability = responseFamily(for: routingKey.capability) else {
            emit(.init(kind: .handlerFailed, detail: "handler completion is not a request family"))
            return
        }
        let payload: [UInt8]
        switch held.value {
        case .noResponse:
            // A stopping runtime cancels its handlers and must not start another one.
            guard state == .running || state == .reconnecting, let next = RuntimeRequestMatching.registrationIndex(
                in: definition.registrations.handlers, after: invocation.registrationIndex,
                for: invocation.action, wire: contractCodec
            ) else { return }
            startHandler(next, for: invocation.action, operation: invocation.operation, lease: lease)
            return
        case .response(let bytes):
            payload = bytes
        case let .remoteError(code, message):
            guard let bytes = makeErrorResponsePayload(capability: responseCapability, code: code, message: message),
                  bytes.count <= definition.capacities.protocolMaximumPayloadBytes else {
                emit(.init(kind: .handlerFailed, detail: "remote error could not be encoded"))
                return
            }
            payload = bytes
        }
        let receipt = publish(
            RuntimeOperation(
                capability: responseCapability,
                sourceID: definition.sourceID,
                correlationID: correlation,
                payload: payload
            ),
            nowMS: monotonicNowMS(), reservation: held.lease, isHandlerReply: true
        )
        // A full retention budget has already reported itself.
        if case .rejected(let rejection) = receipt, rejection != .capacityExceeded {
            emit(.init(kind: .handlerFailed, detail: "handler response was rejected: \(rejection)"))
        }
    }

    func handlerFailed(_ detail: String, registrationIndex: Int = -1) {
        activeHandlers = max(0, activeHandlers - 1)
        decrementHandler(registrationIndex: registrationIndex)
        emit(.init(kind: .handlerFailed, detail: detail))
    }

    private func callHandlerFailed(_ failure: RuntimeCallHandlerFailure, invocation: RuntimeInvocation) {
        guard let reply = failure.reply else {
            handlerFailed(failure.detail, registrationIndex: invocation.registrationIndex)
            return
        }
        emit(.init(kind: .handlerFailed, detail: failure.detail))
        complete(invocation: invocation, result: RuntimeHeld(value: .response(reply), lease: nil))
    }

    func handlerCancelled(_ invocation: RuntimeInvocation) {
        activeHandlers = max(0, activeHandlers - 1)
        decrementHandler(registrationIndex: invocation.registrationIndex)
    }

    func handlerTaskFinished(_ handlerID: UInt64) {
        handlerTasks.removeValue(forKey: handlerID)
    }

    func cancelAndDrainHandlers() async {
        let tasks = Array(handlerTasks.values)
        handlerTasks.removeAll(keepingCapacity: true)
        for task in tasks { task.cancel() }
        for task in tasks { _ = await task.value }
        activeHandlers = 0
        handlerInFlight.removeAll(keepingCapacity: true)
    }

    func decrementHandler(registrationIndex: Int) {
        guard registrationIndex >= 0 else { return }
        let remaining = max(0, handlerInFlight[registrationIndex, default: 0] - 1)
        if remaining == 0 {
            handlerInFlight.removeValue(forKey: registrationIndex)
        } else {
            handlerInFlight[registrationIndex] = remaining
        }
    }
}

private enum HandlerResultAdmission: Sendable {
    case retained(RuntimeHeld<RuntimeHandlerResult>)
    case invalid(String)
    case budgetRejected(RuntimeRetentionRejection)
}

private extension RuntimeHandlerResult {
    // Validate and acquire the response before handing it back to the actor.
    // The existing generated remote-error envelope has its own 1 KiB limit.
    func retained(in budget: RuntimeFrameBudget?, maximumPayloadBytes: Int) -> HandlerResultAdmission {
        switch self {
        case .response(let payload):
            guard !payload.isEmpty else { return .invalid("handler response is empty") }
            guard payload.count <= maximumPayloadBytes else {
                budget?.recordOversize()
                return .invalid("handler response exceeds the payload limit")
            }
            guard let budget else { return .retained(RuntimeHeld(value: self, lease: nil)) }
            let lease: RuntimeFrameLease
            do throws(RuntimeRetentionRejection) {
                lease = try budget.reserve(payload.count)
            } catch {
                return .budgetRejected(error)
            }
            let bytes = payload.withUnsafeBufferPointer { Array($0) }
            return .retained(RuntimeHeld(value: .response(bytes), lease: lease))
        case .remoteError(_, let message) where message.utf8.count > 1_024:
            return .invalid("remote error could not be encoded")
        case .noResponse, .remoteError:
            return .retained(RuntimeHeld(value: self, lease: nil))
        }
    }
}

extension ProtocolExecutor {
    func responseFamily(for request: ProtocolCapability) -> ProtocolCapability? {
        switch request {
        case .discover: .resolve
        case .query: .retrieve
        case .update: .complete
        case .call: .returnEvent
        default: nil
        }
    }
}
