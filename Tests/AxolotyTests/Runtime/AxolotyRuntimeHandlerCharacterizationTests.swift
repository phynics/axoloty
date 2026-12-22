// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Axoloty
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire
import Foundation
import Synchronization
import Testing

extension AxolotyRuntimeTests {
    // MARK: - Selection and Precedence

    @Test("specific Call registration before generic catches matching operation while generic catches others")
    func specificHandlerBeforeGeneric() async throws {
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "handler-order")
        let log = HandlerCallLog()
        _ = try builder.respond(to: .call(operation: "device.read"), maximumConcurrentInvocations: 4) { invocation in
            await log.record(slot: 0, invocation: invocation)
            return .noResponse
        }
        _ = try builder.respond(to: .call(operation: nil), maximumConcurrentInvocations: 4) { invocation in
            await log.record(slot: 1, invocation: invocation)
            return .noResponse
        }
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
        try await runtime.start()

        try #require(await runtime.receive(callFrame(namespace: "handler-order", operation: "device.read", correlation: 1)) == .accepted)
        try await waitUntil("specific handler invocation") { await log.count == 1 }
        try #require(await runtime.receive(callFrame(namespace: "handler-order", operation: "device.write", correlation: 2)) == .accepted)
        try await waitUntil("generic handler catches write") { await log.count == 2 }
        try #require(await runtime.receive(callFrame(namespace: "handler-order", operation: "device.other", correlation: 3)) == .accepted)
        try await waitUntil("generic handler catches other") { await log.count == 3 }

        let entries = await log.entries
        #expect(entries.map(\.slot) == [0, 1, 1])
        #expect(entries.map(\.operation) == ["device.read", "device.write", "device.other"])
        await runtime.close()
    }

    @Test("generic Call registration before specific masks the later specific handler")
    func genericHandlerMasksLaterSpecific() async throws {
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "handler-mask")
        let log = HandlerCallLog()
        _ = try builder.respond(to: .call(operation: nil), maximumConcurrentInvocations: 4) { invocation in
            await log.record(slot: 0, invocation: invocation)
            return .noResponse
        }
        _ = try builder.respond(to: .call(operation: "device.read"), maximumConcurrentInvocations: 4) { invocation in
            await log.record(slot: 1, invocation: invocation)
            return .noResponse
        }
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
        try await runtime.start()

        try #require(await runtime.receive(callFrame(namespace: "handler-mask", operation: "device.read", correlation: 1)) == .accepted)
        try await waitUntil("generic handler receives read") { await log.count == 1 }
        try #require(await runtime.receive(callFrame(namespace: "handler-mask", operation: "device.write", correlation: 2)) == .accepted)
        try await waitUntil("generic handler receives write") { await log.count == 2 }
        let entries = await log.entries
        #expect(entries.map(\.slot) == [0, 0])
        #expect(entries.map(\.operation) == ["device.read", "device.write"])
        await runtime.close()
    }

    @Test("duplicate registrations keep first precedence and do not fall back on saturation")
    func duplicateRegistrationPrecedenceAndNoFallback() async throws {
        let capacities = try RuntimeCapacities(handlersInFlight: 2)
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "handler-dup", capacities: capacities)
        let log = HandlerCallLog()
        let gate = HandlerGate()
        _ = try builder.respond(to: .call(operation: "device.read"), maximumConcurrentInvocations: 1) { invocation in
            await log.record(slot: 0, invocation: invocation)
            await gate.wait()
            return .noResponse
        }
        _ = try builder.respond(to: .call(operation: "device.read"), maximumConcurrentInvocations: 1) { invocation in
            await log.record(slot: 1, invocation: invocation)
            return .noResponse
        }
        _ = try builder.respond(to: .discover, maximumConcurrentInvocations: 1) { invocation in
            await log.record(slot: 2, invocation: invocation)
            return .noResponse
        }
        _ = try builder.respond(to: .discover, maximumConcurrentInvocations: 1) { invocation in
            await log.record(slot: 3, invocation: invocation)
            return .noResponse
        }

        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
        try await runtime.start()
        var diagnostics = await runtime.diagnostics().makeAsyncIterator()

        try #require(await runtime.receive(callFrame(namespace: "handler-dup", operation: "device.read", correlation: 1)) == .accepted)
        try await gate.waitUntilEntered(count: 1)

        // First registration is saturated; dispatch must reject rather than falling back to slot 1.
        try #require(await runtime.receive(callFrame(namespace: "handler-dup", operation: "device.read", correlation: 2)) == .accepted)
        let satDiagnostic = try await nextValue(&diagnostics)
        #expect(satDiagnostic.kind == .capacityExceeded)
        #expect(satDiagnostic.detail == "handler registration concurrency is full")
        #expect(satDiagnostic.observation == .admission(RuntimeAdmissionObservation(
            resource: .handlers,
            outcome: .rejected,
            capacity: 1
        )))
        #expect((await runtime.diagnosticsSnapshot()).handlerSaturation == 1)

        await gate.releaseAll()
        try #require(await runtime.receive(discoverFrame(namespace: "handler-dup", correlation: 3)) == .accepted)
        try await waitUntil("discover handled by first registration") { await log.count == 2 }
        #expect((await log.entries).map(\.slot) == [0, 2])

        // After slot 0 drains, the next Call still goes to slot 0, never slot 1.
        try #require(await runtime.receive(callFrame(namespace: "handler-dup", operation: "device.read", correlation: 4)) == .accepted)
        try await waitUntil("third handler execution") { await log.count == 3 }
        #expect((await log.entries).map(\.slot) == [0, 2, 0])
        await runtime.close()
    }

    // MARK: - Per-Provider Execution Counts

    @Test("single Call executes each matching provider once even after caller retires on first Return")
    func perProviderExecutionCounts() async throws {
        let bus = LoopbackTransportBus()
        let namespace = "provider-counts"
        let callerID = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000001001"))
        let fastID = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000001002"))
        let slowID = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000001003"))
        let correlationID = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000001010"))

        var callerBuilder = try RuntimeBuilder(sourceID: callerID, namespace: namespace)
        let returns = try callerBuilder.events(
            matching: .correlatedResponse(capability: .returnEvent, correlationID: correlationID),
            buffering: .fail(capacity: 4)
        )
        let caller = AxolotyRuntime(
            definition: try callerBuilder.finish(),
            transport: await bus.makeEndpoint(id: callerID)
        )

        let fastCount = Mutex(0)
        var fastBuilder = try RuntimeBuilder(sourceID: fastID, namespace: namespace)
        _ = try fastBuilder.respond(to: .call(operation: "sensor.read")) { _ in
            fastCount.withLock { $0 += 1 }
            return .response(Array(#"{"result":{"provider":"fast"}}"#.utf8))
        }
        let fast = AxolotyRuntime(
            definition: try fastBuilder.finish(),
            transport: await bus.makeEndpoint(id: fastID)
        )

        let slowGate = HandlerGate()
        let slowCount = Mutex(0)
        var slowBuilder = try RuntimeBuilder(sourceID: slowID, namespace: namespace)
        _ = try slowBuilder.respond(to: .call(operation: "sensor.read")) { _ in
            slowCount.withLock { $0 += 1 }
            await slowGate.wait()
            return .response(Array(#"{"result":{"provider":"slow"}}"#.utf8))
        }
        let slow = AxolotyRuntime(
            definition: try slowBuilder.finish(),
            transport: await bus.makeEndpoint(id: slowID)
        )

        try await caller.start()
        try await fast.start()
        try await slow.start()
        defer {
            Task {
                await slowGate.releaseAll()
                await caller.close()
                await fast.close()
                await slow.close()
            }
        }

        try #require(await caller.request(.call(
            correlationID: correlationID,
            operation: "sensor.read",
            payload: Array("{}".utf8),
            timeoutMS: 10_000
        )) == .accepted)

        var iterator = returns.makeAsyncIterator()
        let firstReply = try await nextValue(&iterator)
        #expect(firstReply.context.sourceID == fastID)
        #expect(firstReply.context.correlationID == correlationID)
        #expect(await caller.cancel(correlationID: correlationID))
        #expect((await caller.diagnosticsSnapshot()).pendingRequests == 0)

        try await slowGate.waitUntilEntered(count: 1)
        await slowGate.releaseAll()
        try await waitUntil("slow provider publishes its late Return") {
            await bus.publishedCount(from: slowID) >= 1
        }

        #expect(fastCount.withLock { $0 } == 1)
        #expect(slowCount.withLock { $0 } == 1)
        #expect((await caller.diagnosticsSnapshot()).pendingRequests == 0)
        await caller.close()
        await fast.close()
        await slow.close()
    }

    // MARK: - Concurrency Saturation

    @Test("global handlersInFlight saturation rejects across registrations without emitting invocation events")
    func globalConcurrencySaturation() async throws {
        let capacities = try RuntimeCapacities(handlersInFlight: 2)
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "sat-global", capacities: capacities)
        let gate = HandlerGate()
        let invocationsA = Mutex(0)
        let invocationsB = Mutex(0)
        _ = try builder.respond(to: .call(operation: "op.a"), maximumConcurrentInvocations: 2) { _ in
            invocationsA.withLock { $0 += 1 }
            await gate.wait()
            return .noResponse
        }
        _ = try builder.respond(to: .call(operation: "op.b"), maximumConcurrentInvocations: 2) { _ in
            invocationsB.withLock { $0 += 1 }
            await gate.wait()
            return .noResponse
        }
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        var diagnostics = await runtime.diagnostics().makeAsyncIterator()
        var events = await runtime.events().makeAsyncIterator()

        try #require(await runtime.receive(callFrame(namespace: "sat-global", operation: "op.a", correlation: 1)) == .accepted)
        try #require(await runtime.receive(callFrame(namespace: "sat-global", operation: "op.b", correlation: 2)) == .accepted)
        try await gate.waitUntilEntered(count: 2)

        // Third request hits global handlersInFlight == 2.
        try #require(await runtime.receive(callFrame(namespace: "sat-global", operation: "op.a", correlation: 3)) == .accepted)
        let diagnostic = try await nextValue(&diagnostics)
        #expect(diagnostic.kind == .capacityExceeded)
        #expect(diagnostic.detail == "handler supervision capacity is full")
        #expect(diagnostic.observation == .admission(RuntimeAdmissionObservation(
            resource: .handlers,
            outcome: .rejected,
            capacity: 2
        )))
        #expect((await runtime.diagnosticsSnapshot()).handlerSaturation == 1)
        #expect(invocationsA.withLock { $0 } == 1)
        #expect(invocationsB.withLock { $0 } == 1)
        #expect(await transport.sentCount() == 0)

        // Exactly two .invocation events were emitted (not three).
        var observedInvocations = 0
        for _ in 0..<5 {
            let event = try await nextValue(&events)
            if case .invocation = event {
                observedInvocations += 1
                if observedInvocations == 2 { break }
            }
        }
        #expect(observedInvocations == 2)

        await gate.releaseAll()
        try await waitUntil("handlers release slots") {
            let sent = await runtime.receive(callFrame(namespace: "sat-global", operation: "op.a", correlation: 4))
            return sent == .accepted && invocationsA.withLock { $0 } >= 2
        }
        await gate.releaseAll()
        await runtime.close()
    }

    @Test("per-registration saturation isolates one handler while allowing sibling registrations to run")
    func perRegistrationConcurrencySaturation() async throws {
        let capacities = try RuntimeCapacities(handlersInFlight: 3)
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "sat-reg", capacities: capacities)
        let gateA = HandlerGate()
        let countA = Mutex(0)
        let countB = Mutex(0)
        _ = try builder.respond(to: .call(operation: "op.a"), maximumConcurrentInvocations: 1) { _ in
            countA.withLock { $0 += 1 }
            await gateA.wait()
            return .noResponse
        }
        _ = try builder.respond(to: .call(operation: "op.b"), maximumConcurrentInvocations: 2) { _ in
            countB.withLock { $0 += 1 }
            return .response(Array(#"{"result":1}"#.utf8))
        }
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        var diagnostics = await runtime.diagnostics().makeAsyncIterator()

        try #require(await runtime.receive(callFrame(namespace: "sat-reg", operation: "op.a", correlation: 1)) == .accepted)
        try await gateA.waitUntilEntered(count: 1)

        // Second op.a saturates slot 0 (max 1), while op.b (slot 1) still executes.
        try #require(await runtime.receive(callFrame(namespace: "sat-reg", operation: "op.a", correlation: 2)) == .accepted)
        let diagnostic = try await nextValue(&diagnostics)
        #expect(diagnostic.kind == .capacityExceeded)
        #expect(diagnostic.detail == "handler registration concurrency is full")
        #expect(diagnostic.observation == .admission(RuntimeAdmissionObservation(
            resource: .handlers,
            outcome: .rejected,
            capacity: 1
        )))

        try #require(await runtime.receive(callFrame(namespace: "sat-reg", operation: "op.b", correlation: 3)) == .accepted)
        try await waitUntil("sibling registration responds while op.a is saturated") {
            await transport.sentCount() == 1
        }
        #expect(countA.withLock { $0 } == 1)
        #expect(countB.withLock { $0 } == 1)

        await gateA.releaseAll()
        try await waitUntil("slot 0 accepts work again after drain") {
            _ = await runtime.receive(callFrame(namespace: "sat-reg", operation: "op.a", correlation: 4))
            await gateA.releaseAll()
            return countA.withLock { $0 } >= 2
        }
        await runtime.close()
    }

    // MARK: - Response Encoding and Publication Failures

    @Test("empty handler response differs between non-hosted (silent drop) and hosted (handlerFailed)")
    func emptyHandlerResponseCharacterization() async throws {
        // Non-hosted (`outboundBudget == nil`): `retained(in: nil)` skips `.invalid("handler response is empty")`,
        // `complete()` calls `publish()` which fails `guard !operation.payload.isEmpty` before yielding `.transition`,
        // and `complete()` discards the receipt without emitting any diagnostic.
        do {
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: "empty-nonhosted")
            _ = try builder.respond(to: .call(operation: "op.empty")) { _ in .response([]) }
            let transport = TestTransport()
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await runtime.start()
            var events = await runtime.events().makeAsyncIterator()

            try #require(await runtime.receive(callFrame(namespace: "empty-nonhosted", operation: "op.empty", correlation: 1)) == .accepted)
            // Wait for invocation and handler completion by checking a follow-up invocation on maxConcurrent=1.
            _ = try await nextValue(&events) // .transition(.accepted) for inbound
            _ = try await nextValue(&events) // .invocation(...)
            try #require(await runtime.receive(callFrame(namespace: "empty-nonhosted", operation: "op.empty", correlation: 2)) == .accepted)
            _ = try await nextValue(&events) // .transition(.accepted)
            _ = try await nextValue(&events) // .invocation(...) — confirms first handler already decremented slot

            let snapshot = await runtime.diagnosticsSnapshot()
            #expect(snapshot.diagnosticsEmitted == 0)
            #expect(snapshot.handlerSaturation == 0)
            #expect(await transport.sentCount() == 0)
            await runtime.close()
        }

        // Hosted (`outboundBudget != nil`): `retained(in:)` returns `.invalid("handler response is empty")`
        // and emits `.handlerFailed` diagnostic.
        do {
            var builder = try RuntimeBuilder(
                sourceID: .zero,
                namespace: "empty-hosted",
                capacities: try runtimeRetentionTrial()
            )
            _ = try builder.respond(to: .call(operation: "op.empty")) { _ in .response([]) }
            let transport = TestTransport()
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await runtime.start()
            var diagnostics = await runtime.diagnostics().makeAsyncIterator()

            try #require(await runtime.receive(callFrame(namespace: "empty-hosted", operation: "op.empty", correlation: 1)) == .accepted)
            let diagnostic = try await nextValue(&diagnostics)
            #expect(diagnostic.kind == .handlerFailed)
            #expect(diagnostic.detail == "handler response is empty")
            #expect(await transport.sentCount() == 0)
            #expect((await runtime.diagnosticsSnapshot()).outboundRetention?.frames == 0)
            await runtime.close()
        }
    }

    @Test("malformed DTO response payload is rejected by publish, discards receipt without handlerFailed, and releases lease")
    func malformedResponsePayloadCharacterization() async throws {
        var builder = try RuntimeBuilder(
            sourceID: .zero,
            namespace: "bad-response",
            capacities: try runtimeRetentionTrial()
        )
        // Discover expects Resolve (`{"object":{...}}`); `{}` or invalid JSON fails protocol validation.
        _ = try builder.respond(to: .discover) { _ in
            .response(Array("{malformed".utf8))
        }
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        var events = await runtime.events().makeAsyncIterator()

        try #require(await runtime.receive(discoverFrame(namespace: "bad-response", correlation: 1)) == .accepted)

        var sawRejectedTransition = false
        for _ in 0..<6 {
            let event = try await nextValue(&events)
            if case .transition(.rejected(.protocol(.malformedPayload))) = event {
                sawRejectedTransition = true
                break
            }
        }
        #expect(sawRejectedTransition)
        let snapshot = await runtime.diagnosticsSnapshot()
        #expect(snapshot.diagnosticsEmitted == 0)
        #expect(snapshot.outboundRetention?.frames == 0)
        #expect(snapshot.ingressRetention?.frames == 0)
        #expect(await transport.sentCount() == 0)
        await runtime.close()
    }

    @Test("remoteError encoding failure beyond 1 KiB emits handlerFailed without transport publication")
    func remoteErrorEncodingFailureCharacterization() async throws {
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "err-encode")
        // 1,015 bytes passes the 1,024-byte raw message check in retained(in:) on non-hosted
        // and fails inside makeErrorResponsePayload(capacity: 1024) due to JSON wrapper overhead.
        _ = try builder.respond(to: .call(operation: "op.boundary")) { _ in
            .remoteError(code: 500, message: String(repeating: "a", count: 1_015))
        }
        // > 1,024 bytes fails in retained(in:) on hosted, or in makeErrorResponsePayload on non-hosted.
        _ = try builder.respond(to: .call(operation: "op.over")) { _ in
            .remoteError(code: 500, message: String(repeating: "b", count: 1_025))
        }
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        var diagnostics = await runtime.diagnostics().makeAsyncIterator()

        try #require(await runtime.receive(callFrame(namespace: "err-encode", operation: "op.boundary", correlation: 1)) == .accepted)
        let first = try await nextValue(&diagnostics)
        #expect(first.kind == .handlerFailed)
        #expect(first.detail == "remote error could not be encoded")

        try #require(await runtime.receive(callFrame(namespace: "err-encode", operation: "op.over", correlation: 2)) == .accepted)
        let second = try await nextValue(&diagnostics)
        #expect(second.kind == .handlerFailed)
        #expect(second.detail == "remote error could not be encoded")

        #expect(await transport.sentCount() == 0)
        await runtime.close()
    }

    @Test("response exceeding protocolMaximumPayloadBytes behaves differently on non-hosted vs hosted")
    func oversizedHandlerResponseCharacterization() async throws {
        // Non-hosted: `retained(in: nil)` admits 129 bytes; `publish()` rejects `.capacityExceeded`
        // with `.transition(.rejected(.capacityExceeded))` and no diagnostic.
        do {
            let capacities = try RuntimeCapacities(protocolMaximumPayloadBytes: 128)
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: "over-nonhosted", capacities: capacities)
            let oversized = Array(("{\"result\":\"" + String(repeating: "x", count: 120) + "\"}").utf8)
            try #require(oversized.count > 128)
            _ = try builder.respond(to: .call(operation: "op.big")) { _ in .response(oversized) }
            let transport = TestTransport()
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await runtime.start()
            var events = await runtime.events().makeAsyncIterator()

            try #require(await runtime.receive(callFrame(namespace: "over-nonhosted", operation: "op.big", correlation: 1)) == .accepted)
            var sawCapacityRejected = false
            for _ in 0..<6 {
                if case .transition(.rejected(.capacityExceeded)) = try await nextValue(&events) {
                    sawCapacityRejected = true
                    break
                }
            }
            #expect(sawCapacityRejected)
            #expect((await runtime.diagnosticsSnapshot()).diagnosticsEmitted == 0)
            #expect(await transport.sentCount() == 0)
            await runtime.close()
        }

        // Hosted: `outboundBudget.reserve` rejects with `.size`, emits `.capacityExceeded` diagnostic
        // without `.handlerFailed`, and records `sizeRejections == 1`.
        do {
            let policy = try RuntimeHostedLimits(maximumPayloadBytes: 4_096, maximumRetainedFrames: 1)
            let capacities = RuntimeCapacities(hosted: policy, base: try RuntimeCapacities())
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: "over-hosted", capacities: capacities)
            let oversized = Array(("{\"result\":\"" + String(repeating: "x", count: 4_100) + "\"}").utf8)
            _ = try builder.respond(to: .call(operation: "op.big")) { _ in .response(oversized) }
            let transport = TestTransport(maximumPayloadBytes: 4_096)
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            try await runtime.start()
            var diagnostics = await runtime.diagnostics().makeAsyncIterator()

            try #require(await runtime.receive(callFrame(namespace: "over-hosted", operation: "op.big", correlation: 1)) == .accepted)
            let diagnostic = try await nextValue(&diagnostics)
            #expect(diagnostic.kind == .capacityExceeded)
            #expect((await runtime.diagnosticsSnapshot()).outboundRetention?.sizeRejections == 1)
            #expect((await runtime.diagnosticsSnapshot()).dispatchSaturation == 0)
            #expect(await transport.sentCount() == 0)
            await runtime.close()
        }
    }

    @Test("response publication failure on full dispatch queue emits dispatch capacityExceeded without handlerFailed")
    func responseDispatchQueueSaturationCharacterization() async throws {
        let capacities = try RuntimeCapacities(dispatch: 1)
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "pub-sat", capacities: capacities)
        let gate = HandlerGate()
        _ = try builder.respond(to: .call(operation: "op.reply")) { _ in
            await gate.wait()
            return .response(Array(#"{"result":7}"#.utf8))
        }
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        var diagnostics = await runtime.diagnostics().makeAsyncIterator()

        // Admit the inbound Call while the dispatch queue is free, then let the
        // handler suspend before it tries to publish its response.
        try #require(await runtime.receive(callFrame(namespace: "pub-sat", operation: "op.reply", correlation: 1)) == .accepted)
        try await gate.waitUntilEntered(count: 1)

        // Park one transport publication in its send call so the single
        // dispatch slot remains occupied when the handler resumes.
        await transport.blockNextPublication()
        try #require(await runtime.publish(.channel(identifier: "blocker", payload: Array(#"{"privateData":{}}"#.utf8))) == .accepted)
        try await waitUntil("dispatch slot occupied") { await transport.waitingForPublication() }

        await gate.releaseAll()
        let diagnostic = try await nextValue(&diagnostics)
        #expect(diagnostic.kind == .capacityExceeded)
        #expect(diagnostic.detail == "outbound dispatch queue is full")
        #expect(diagnostic.observation == .admission(RuntimeAdmissionObservation(
            resource: .dispatch,
            outcome: .rejected,
            capacity: 1
        )))
        let snapshot = await runtime.diagnosticsSnapshot()
        #expect(snapshot.dispatchSaturation == 1)
        #expect(snapshot.handlerSaturation == 0)

        await transport.releasePublication()
        try await waitUntil("only the blocker was published") { await transport.sentCount() == 1 }
        #expect(await transport.deliveredMessages().count == 1)
        await runtime.close()
    }

    @Test("transport failure when sending a handler response transitions to reconnecting and never replays the response")
    func responseTransportFailureAndNoReplay() async throws {
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "pub-fail")
        _ = try builder.respond(to: .call(operation: "op.reply")) { _ in
            .response(Array(#"{"result":99}"#.utf8))
        }
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        var diagnostics = await runtime.diagnostics().makeAsyncIterator()

        await transport.failNextPublication()
        try #require(await runtime.receive(callFrame(namespace: "pub-fail", operation: "op.reply", correlation: 1)) == .accepted)

        let failureDiagnostic = try await nextValue(&diagnostics)
        #expect(failureDiagnostic.kind == .transportFailed)
        try await waitUntil("runtime enters reconnecting on response send failure") {
            await runtime.state() == .reconnecting
        }

        await runtime.reconnect()
        try await waitUntil("runtime returns to running") { await runtime.state() == .running }
        #expect(await transport.deliveredMessages().isEmpty)
        await runtime.close()
    }

    @Test("non-request handler returning a response exits silently because correlationID is nil")
    func nonRequestHandlerResponseExitsSilently() async throws {
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "non-req")
        let handled = Mutex(0)
        _ = try builder.respond(to: .advertise) { _ in
            handled.withLock { $0 += 1 }
            return .response(Array("{}".utf8))
        }
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        var diagnostics = await runtime.diagnostics().makeAsyncIterator()

        let advPayload = Array(#"{"object":{"objectId":"00000000-0000-4000-8000-000000000901","coreType":"CoatyObject","objectType":"coaty.test.Obj","name":"n"}}"#.utf8)
        try #require(await runtime.receive(.profile(
            route: "coaty/3/non-req/ADV:coaty.test.Obj/00000000-0000-4000-8000-000000000902",
            payload: advPayload,
            nowMS: 1
        )) == .accepted)
        try await waitUntil("advertise handler invoked") { handled.withLock { $0 } == 1 }
        // The inbound Advertise emits one presence diagnostic; completion adds
        // no handlerFailed and no transport publication for the stray response.
        let diagnostic = try await nextValue(&diagnostics)
        #expect(diagnostic.kind == .presenceChanged)
        let snapshot = await runtime.diagnosticsSnapshot()
        #expect(snapshot.diagnosticsEmitted == 1)
        #expect(await transport.sentCount() == 0)
        await runtime.close()
    }

    // MARK: - Handler Throws and Cancellation

    @Test("handler throwing CancellationError invokes handlerCancelled without handlerFailed diagnostic")
    func handlerThrowsCancellationError() async throws {
        let capacities = try RuntimeCapacities(handlersInFlight: 1)
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "cancel-throw", capacities: capacities)
        let invocations = Mutex(0)
        _ = try builder.respond(to: .call(operation: "op.cancel")) { _ in
            let attempt = invocations.withLock { current -> Int in
                current += 1
                return current
            }
            if attempt == 1 {
                throw CancellationError()
            }
            return .response(Array(#"{"result":true}"#.utf8))
        }
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()

        try #require(await runtime.receive(callFrame(namespace: "cancel-throw", operation: "op.cancel", correlation: 1)) == .accepted)
        try await waitUntil("first invocation completes") { invocations.withLock { $0 } == 1 }
        // Slot 0 must be released so a second invocation on handlersInFlight == 1 succeeds.
        try #require(await runtime.receive(callFrame(namespace: "cancel-throw", operation: "op.cancel", correlation: 2)) == .accepted)
        try await waitUntil("second invocation publishes response") { await transport.sentCount() == 1 }
        #expect((await runtime.diagnosticsSnapshot()).diagnosticsEmitted == 0)
        #expect((await runtime.diagnosticsSnapshot()).handlerSaturation == 0)
        await runtime.close()
    }

    @Test("handler throwing domain error emits handlerFailed, sends no reply, and releases slot")
    func handlerThrowsDomainError() async throws {
        let capacities = try RuntimeCapacities(handlersInFlight: 1)
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "domain-throw", capacities: capacities)
        let invocations = Mutex(0)
        _ = try builder.respond(to: .call(operation: "op.fail")) { _ in
            let attempt = invocations.withLock { current -> Int in
                current += 1
                return current
            }
            if attempt == 1 {
                throw CharacterizationHandlerError.boom
            }
            return .response(Array(#"{"result":2}"#.utf8))
        }
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        var diagnostics = await runtime.diagnostics().makeAsyncIterator()

        try #require(await runtime.receive(callFrame(namespace: "domain-throw", operation: "op.fail", correlation: 1)) == .accepted)
        let diagnostic = try await nextValue(&diagnostics)
        #expect(diagnostic.kind == .handlerFailed)
        #expect(diagnostic.detail.contains("boom"))
        #expect(await transport.sentCount() == 0)

        try #require(await runtime.receive(callFrame(namespace: "domain-throw", operation: "op.fail", correlation: 2)) == .accepted)
        try await waitUntil("slot released after error throw") { await transport.sentCount() == 1 }
        await runtime.close()
    }

    // MARK: - Noncooperative Cancellation and Shutdown

    @Test("noncooperative handler returning a response after stop cancels it blocks stop and discards its reply")
    func noncooperativeReturnDuringStop() async throws {
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "noncoop-return")
        let gate = HandlerGate()
        let observedCancellation = Mutex(false)
        _ = try builder.respond(to: .call(operation: "op.slow")) { _ in
            await gate.wait()
            observedCancellation.withLock { $0 = Task.isCancelled }
            return .response(Array(#"{"result":"late"}"#.utf8))
        }
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()

        try #require(await runtime.receive(callFrame(namespace: "noncoop-return", operation: "op.slow", correlation: 1)) == .accepted)
        try await gate.waitUntilEntered(count: 1)

        let stopTask = Task { await runtime.stop() }
        try await waitUntil("runtime enters stopping state while draining handler") {
            await runtime.state() == .stopping
        }
        // Stop must remain suspended while the noncooperative handler has not returned.
        try await Task.sleep(for: .milliseconds(30))
        #expect(await runtime.state() == .stopping)

        await gate.releaseAll()
        await stopTask.value

        #expect(observedCancellation.withLock { $0 })
        #expect(await runtime.state() == .stopped)
        #expect(await transport.sentCount() == 0)
        #expect((await runtime.diagnosticsSnapshot()).diagnosticsEmitted == 0)
        await runtime.close()
    }

    @Test("noncooperative handler throwing a non-cancellation error during close waits and emits handlerFailed")
    func noncooperativeThrowDuringClose() async throws {
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "noncoop-throw")
        let gate = HandlerGate()
        let observedCancellation = Mutex(false)
        _ = try builder.respond(to: .call(operation: "op.slow")) { _ in
            await gate.wait()
            observedCancellation.withLock { $0 = Task.isCancelled }
            throw CharacterizationHandlerError.boom
        }
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        var diagnostics = await runtime.diagnostics().makeAsyncIterator()

        try #require(await runtime.receive(callFrame(namespace: "noncoop-throw", operation: "op.slow", correlation: 1)) == .accepted)
        try await gate.waitUntilEntered(count: 1)

        let closeTask = Task { await runtime.close() }
        try await waitUntil("runtime enters stopping before handler exits") {
            await runtime.state() == .stopping
        }
        await gate.releaseAll()
        await closeTask.value

        #expect(observedCancellation.withLock { $0 })
        #expect(await runtime.state() == .closed)
        let diagnostic = try await nextValue(&diagnostics)
        #expect(diagnostic.kind == .handlerFailed)
        #expect(diagnostic.detail.contains("boom"))
        #expect(await transport.sentCount() == 0)
    }

    @Test("cooperative handler cancelled during stop completes shutdown promptly without handlerFailed")
    func cooperativeCancellationDuringStop() async throws {
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "coop-stop")
        let entered = HandlerGate()
        _ = try builder.respond(to: .call(operation: "op.sleep")) { _ in
            await entered.signalAndSleep()
            return .response(Array(#"{"result":1}"#.utf8))
        }
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()

        try #require(await runtime.receive(callFrame(namespace: "coop-stop", operation: "op.sleep", correlation: 1)) == .accepted)
        try await entered.waitUntilEntered(count: 1)

        try await withTimeout("cooperative stop") {
            await runtime.stop()
        }
        #expect(await runtime.state() == .stopped)
        #expect(await transport.sentCount() == 0)
        #expect((await runtime.diagnosticsSnapshot()).diagnosticsEmitted == 0)
        await runtime.close()
    }
}

// MARK: - Helpers

private enum CharacterizationHandlerError: Error, CustomStringConvertible {
    case boom

    var description: String { "boom" }
}

private func callFrame(namespace: String, operation: String?, correlation: UInt8) -> RuntimeInboundFrame {
    let source = "00000000-0000-4000-8000-000000000101"
    let suffix = String(format: "%02x", correlation)
    let corr = "00000000-0000-4000-8000-0000000002\(suffix)"
    let event = operation.map { "CLL:\($0)" } ?? "CLL"
    return .profile(
        route: "coaty/3/\(namespace)/\(event)/\(source)/\(corr)",
        payload: Array("{\"parameters\":{\"seq\":\(correlation)}}".utf8),
        nowMS: UInt32(correlation)
    )
}

private func discoverFrame(namespace: String, correlation: UInt8) -> RuntimeInboundFrame {
    let source = "00000000-0000-4000-8000-000000000101"
    let suffix = String(format: "%02x", correlation)
    let corr = "00000000-0000-4000-8000-0000000003\(suffix)"
    return .profile(
        route: "coaty/3/\(namespace)/DSC/\(source)/\(corr)",
        payload: Array("{\"objectTypes\":[\"com.example.Thing\"]}".utf8),
        nowMS: UInt32(correlation)
    )
}

private actor HandlerCallLog {
    struct Entry: Sendable {
        let slot: Int
        let operation: String?
    }

    private(set) var entries: [Entry] = []
    var count: Int { entries.count }

    func record(slot: Int, invocation: RuntimeInvocation) {
        entries.append(Entry(slot: slot, operation: invocation.operation))
    }
}

private actor HandlerGate {
    private var entered = 0
    private var released = false
    private var waitContinuations: [CheckedContinuation<Void, Never>] = []
    private var enterContinuations: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []

    func wait() async {
        entered += 1
        resumeEnterWaiters()
        guard !released else { return }
        await withCheckedContinuation { continuation in
            if released {
                continuation.resume()
            } else {
                waitContinuations.append(continuation)
            }
        }
    }

    func signalAndSleep() async {
        entered += 1
        resumeEnterWaiters()
        try? await Task.sleep(for: .seconds(30))
    }

    func waitUntilEntered(count target: Int) async throws {
        if entered >= target { return }
        try await withTimeout("handler gate entry \(target)") {
            await self.awaitEntry(target: target)
        }
    }

    private func awaitEntry(target: Int) async {
        if entered >= target { return }
        await withCheckedContinuation { continuation in
            if entered >= target {
                continuation.resume()
            } else {
                enterContinuations.append((target, continuation))
            }
        }
    }

    func releaseAll() {
        released = true
        let waiters = waitContinuations
        waitContinuations.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func resumeEnterWaiters() {
        var remaining: [(target: Int, continuation: CheckedContinuation<Void, Never>)] = []
        for waiter in enterContinuations {
            if entered >= waiter.target {
                waiter.continuation.resume()
            } else {
                remaining.append(waiter)
            }
        }
        enterContinuations = remaining
    }
}

private actor LoopbackTransportBus {
    private var endpoints: [UUID16: LoopbackEndpoint] = [:]
    private var publishedBySource: [UUID16: Int] = [:]

    func makeEndpoint(id: UUID16) -> LoopbackEndpoint {
        let endpoint = LoopbackEndpoint(id: id, bus: self)
        endpoints[id] = endpoint
        return endpoint
    }

    func publish(_ message: RuntimeOutboundMessage, from sender: UUID16) async {
        publishedBySource[sender, default: 0] += 1
        for (id, endpoint) in endpoints where id != sender {
            await endpoint.deliver(route: message.route, payload: message.payload)
        }
    }

    func publishedCount(from source: UUID16) -> Int {
        publishedBySource[source, default: 0]
    }
}

private actor LoopbackEndpoint: AxolotyRuntimeTransport {
    nonisolated let capabilities: RuntimeTransportCapabilities = [.profileInterest]
    nonisolated let wireProfile: WireProfile = .coaty3JSON
    private let id: UUID16
    private let bus: LoopbackTransportBus
    private var receive: (@Sendable (RuntimeInboundFrame) -> Void)?
    private var activeNamespace: String?

    init(id: UUID16, bus: LoopbackTransportBus) {
        self.id = id
        self.bus = bus
    }

    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
        lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {
        _ = lastWill
        self.receive = receive
    }

    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async { _ = handler }

    func activateProfileInterest(namespace: String) async throws(AxolotyError) {
        activeNamespace = namespace
    }

    func deactivateProfileInterest(namespace: String) async throws(AxolotyError) {
        if activeNamespace == namespace { activeNamespace = nil }
    }

    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        if case let .publish(message) = effect {
            await bus.publish(message, from: id)
        }
    }

    func stop() async {
        receive = nil
        activeNamespace = nil
    }

    func deliver(route: String, payload: [UInt8]) {
        guard let activeNamespace, route.hasPrefix("coaty/3/\(activeNamespace)/") else { return }
        receive?(.profile(route: route, payload: payload, nowMS: 1))
    }
}
