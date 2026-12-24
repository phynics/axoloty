// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
@testable import Axoloty
import AxolotyObjectModel
import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire

private func peerChannel(nowMS: UInt32) -> RuntimeInboundFrame {
    .profile(
        route: "coaty/3/test/CHN:probe/00000000-0000-4000-8000-000000000901",
        payload: Array(#"{"privateData":{}}"#.utf8),
        nowMS: nowMS
    )
}

extension AxolotyRuntimeTests {
    @Test("the ingress relay offers half of its queue as room and counts the waiting frames")
    func ingressRelayReportsRoom() throws {
        let relay = RuntimeTransportIngressRelay(budget: nil, maximumRouteBytes: 256)
        // Nothing reads the queue yet, so received frames are discarded.
        #expect(relay.room == .max)

        let pipe = AsyncStream<RuntimeIngress>.makeStream(bufferingPolicy: .bufferingOldest(4))
        relay.install(pipe.continuation, epoch: 1, capacity: 4)
        #expect(relay.room == 2)
        for expected in [1, 0, 0] {
            #expect(relay.yield(peerChannel(nowMS: 1)) == nil)
            #expect(relay.room == expected)
        }
        relay.frameTaken(epoch: 0)
        #expect(relay.room == 0)
        relay.frameTaken(epoch: 1)
        relay.frameTaken(epoch: 1)
        #expect(relay.room == 1)

        let next = AsyncStream<RuntimeIngress>.makeStream(bufferingPolicy: .bufferingOldest(1))
        relay.install(next.continuation, epoch: 2, capacity: 1)
        #expect(relay.room == 1)
        relay.finish()
        #expect(relay.room == .max)
    }

    @Test("the ingress relay counts payloads that a hosted runtime holds outside the queue")
    func ingressRelayRoomCountsReservations() throws {
        let limits = try RuntimeHostedLimits(
            maximumPayloadBytes: 100, maximumRetainedFrames: 6, maximumRetainedBytes: 500
        )
        let budget = RuntimeFrameBudget(limits)
        let relay = RuntimeTransportIngressRelay(budget: budget, maximumRouteBytes: 256)
        let pipe = AsyncStream<RuntimeIngress>.makeStream(bufferingPolicy: .bufferingOldest(64))
        relay.install(pipe.continuation, epoch: 1, capacity: 64)
        // The bytes allow five frames of the largest size.
        #expect(relay.room == 5)

        var held = try (0..<5).map { _ in try budget.reserve(1) }
        #expect(held.count == 5)
        #expect(relay.room == 1)
        #expect(relay.yield(peerChannel(nowMS: 1)) == nil)
        #expect(relay.room == 0)
        held.removeAll()
        #expect(relay.room == 4)
    }

    @Test("the ingress relay is full only while the pump has frames to take")
    func ingressRelayReportsAFullQueue() throws {
        let limits = try RuntimeHostedLimits(
            maximumPayloadBytes: 100, maximumRetainedFrames: 6, maximumRetainedBytes: 500
        )
        let budget = RuntimeFrameBudget(limits)
        let relay = RuntimeTransportIngressRelay(budget: budget, maximumRouteBytes: 256)
        #expect(!relay.isFull)
        let pipe = AsyncStream<RuntimeIngress>.makeStream(bufferingPolicy: .bufferingOldest(4))
        relay.install(pipe.continuation, epoch: 1, capacity: 4)
        for _ in 0..<2 { #expect(relay.yield(peerChannel(nowMS: 1)) == nil) }
        // A start waits for acknowledgements on the same connection.
        #expect(relay.room == 0)
        #expect(!relay.isFull)
        relay.startReading(epoch: 0)
        #expect(!relay.isFull)
        relay.startReading(epoch: 1)
        #expect(relay.isFull)

        for _ in 0..<2 { relay.frameTaken(epoch: 1) }
        let held = try (0..<4).map { _ in try budget.reserve(1) }
        // Handlers can hold these for any time, and no frame waits.
        #expect(relay.room == 0)
        #expect(!relay.isFull)
        #expect(held.count == 4)
        relay.finish()
        #expect(!relay.isFull)
    }

    @Test("a full outbound queue does not refuse inbound deliveries")
    func inboundDeliverySurvivesFullOutboundQueue() async throws {
        let builder = try RuntimeBuilder(
            sourceID: .zero, namespace: "test", capacities: try RuntimeCapacities(dispatch: 1)
        )
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        await transport.blockNextPublication()
        #expect(await runtime.publish(.channel(
            identifier: "blocked", payload: Array(#"{"privateData":{}}"#.utf8)
        )) == .accepted)
        try await waitUntil("blocked publication") { await transport.waitingForPublication() }

        #expect(await runtime.receive(peerChannel(nowMS: 1)) == .accepted)

        await transport.releasePublication()
        await runtime.stop()
    }

    @Test("an inbound Associate refused by the full outbound queue reports an admission diagnostic")
    func refusedInboundAssociateReportsAdmission() async throws {
        var builder = try RuntimeBuilder(
            sourceID: .zero, namespace: "test", capacities: try RuntimeCapacities(dispatch: 1)
        )
        let metadata: StaticString = """
        {"objectId":"00000000-0000-4000-8000-000000000812","objectType":"coaty.IoActor","name":"actor","coreType":"IoActor","valueType":"com.example.Bool"}
        """
        let actor = try builder.ioActor(metadata: Object<IoActorMetadata>(decoding: ByteSlice(
            bytes: metadata.utf8Start, length: metadata.utf8CodeUnitCount
        )), as: Bool.self) { _, _ in }
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        var diagnostics = await runtime.diagnostics().makeAsyncIterator()
        await transport.blockNextPublication()
        #expect(await runtime.publish(.channel(
            identifier: "blocked", payload: Array(#"{"privateData":{}}"#.utf8)
        )) == .accepted)
        try await waitUntil("blocked publication") { await transport.waitingForPublication() }

        let source = "00000000-0000-4000-8000-000000000811"
        await transport.deliver(.profile(
            route: "coaty/3/test/ASC:context/\(source)",
            payload: Array(#"{"ioSourceId":"\#(source)","ioActorId":"00000000-0000-4000-8000-000000000812","associatingRoute":"external/route"}"#.utf8),
            nowMS: 1
        ))

        var diagnostic = try await nextValue(&diagnostics)
        while diagnostic.kind != .capacityExceeded { diagnostic = try await nextValue(&diagnostics) }
        #expect(diagnostic.observation == .admission(RuntimeAdmissionObservation(
            resource: .dispatch, outcome: .rejected, capacity: 1
        )))
        #expect(await runtime.diagnosticsSnapshot().dispatchSaturation == 1)
        #expect(try await runtime.io.state(of: actor).associationCount == 0)

        await transport.releasePublication()
        await runtime.stop()
    }
}

/// The two ways a runtime reaches `.running` through a blocked advertisement.
enum RuntimeReadinessAttempt: CaseIterable, Sendable {
    case start
    case reconnect
}

/// A runtime whose start or reconnect waits in its identity advertisement.
private struct BlockedAttempt {
    let runtime: AxolotyRuntime
    let transport = TestTransport()
    let events: RuntimeEventStream
    let attempt: Task<Void, any Error>

    init(_ kind: RuntimeReadinessAttempt, ingress: Int = 64) async throws {
        var builder = try RuntimeBuilder(
            identity: try RuntimeIdentity(id: .zero, name: "attempt"),
            namespace: "test",
            capacities: try RuntimeCapacities(ingress: ingress)
        )
        events = try builder.events(matching: .channel(identifier: "probe"), buffering: .dropOldest(capacity: 8))
        runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        if kind == .reconnect { try await runtime.start() }
        await transport.blockNextPublication()
        attempt = Task { [runtime] in
            switch kind {
            case .start: try await runtime.start()
            case .reconnect: await runtime.reconnect()
            }
        }
        try await waitUntil("blocked advertisement") { [transport] in await transport.waitingForPublication() }
    }

    /// Lets the advertisement finish and checks that the attempt failed
    /// without ending a runtime that can still reconnect.
    ///
    /// - Parameters:
    ///   - code: The error that a failed start throws.
    ///   - cause: The one diagnostic that reports the cause.
    func expectRetryableFailure(
        _ kind: RuntimeReadinessAttempt, code: AxolotyError.RuntimeErrorCode, cause: RuntimeDiagnostic.Kind
    ) async throws {
        await transport.releasePublication()
        switch kind {
        case .start:
            let error = await #expect(throws: AxolotyError.self) { try await attempt.value }
            guard case .runtime(code: code, _)? = error else {
                Issue.record("unexpected \(String(describing: error))")
                return
            }
            try await waitUntil("failed start torn down") { [runtime] in await runtime.state() == .stopped }
        case .reconnect:
            try await attempt.value
            #expect(await runtime.state() == .reconnecting)
            await runtime.reconnect()
            #expect(await runtime.state() == .running)
            await transport.deliver(peerChannel(nowMS: 9))
            var iterator = events.makeAsyncIterator()
            #expect(try await nextValue(&iterator).context.receiptTimeMS == 9)
        }
        #expect(await transport.lifecycle.contains("stop"))
        await runtime.close()

        var failures: [RuntimeDiagnostic.Kind] = []
        for await diagnostic in await runtime.diagnostics()
        where diagnostic.kind == .transportFailed || diagnostic.kind == .capacityExceeded {
            failures.append(diagnostic.kind)
        }
        // A failed start also ends the runtime, which has its own diagnostic.
        #expect(failures == (kind == .start ? [cause, .transportFailed] : [cause]))
    }
}

extension AxolotyRuntimeTests {
    @Test("frames received before the runtime runs are delivered in order", arguments: RuntimeReadinessAttempt.allCases)
    func framesReceivedBeforeRunningAreDelivered(_ kind: RuntimeReadinessAttempt) async throws {
        let blocked = try await BlockedAttempt(kind)
        for nowMS: UInt32 in 1...3 { await blocked.transport.deliver(peerChannel(nowMS: nowMS)) }
        await blocked.transport.releasePublication()
        try await blocked.attempt.value

        var iterator = blocked.events.makeAsyncIterator()
        for nowMS: UInt32 in 1...3 {
            #expect(try await nextValue(&iterator).context.receiptTimeMS == nowMS)
        }
        await blocked.runtime.stop()
    }

    @Test("a burst above the ingress queue fails only that attempt", arguments: RuntimeReadinessAttempt.allCases)
    func ingressBurstBeforeRunningFailsAttempt(_ kind: RuntimeReadinessAttempt) async throws {
        let blocked = try await BlockedAttempt(kind, ingress: 2)
        for nowMS: UInt32 in 1...3 { await blocked.transport.deliver(peerChannel(nowMS: nowMS)) }
        try await blocked.expectRetryableFailure(kind, code: .capacityExceeded, cause: .capacityExceeded)
        let snapshot = await blocked.runtime.diagnosticsSnapshot()
        #expect(snapshot.ingressSaturation == 1)
        #expect(snapshot.transportFailures == 0)
    }

    @Test("a connection lost before the runtime runs fails the attempt", arguments: RuntimeReadinessAttempt.allCases)
    func connectionLostBeforeRunningFailsAttempt(_ kind: RuntimeReadinessAttempt) async throws {
        let blocked = try await BlockedAttempt(kind)
        await blocked.transport.reportFailure()
        try await waitUntil("recorded failure") { await blocked.runtime.diagnosticsSnapshot().transportFailures == 1 }
        try await blocked.expectRetryableFailure(kind, code: .brokerUnavailable, cause: .transportFailed)
        #expect(await blocked.runtime.diagnosticsSnapshot().transportFailures == 1)
    }

    @Test(
        "a second loss during soft recovery keeps reconnecting until the next recovery",
        arguments: [false, true], [false, true]
    )
    func lossDuringSoftRecovery(recoversDuringAttempt: Bool, advertisementFails: Bool) async throws {
        let builder = try RuntimeBuilder(identity: try RuntimeIdentity(id: .zero, name: "soft"), namespace: "test")
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        await transport.reportFailure()
        try await waitUntil("lost session") { await runtime.state() == .reconnecting }
        await transport.blockNextPublication()
        await transport.recover()
        try await waitUntil("blocked advertisement") { await transport.waitingForPublication() }
        await transport.reportFailure()
        try await waitUntil("second loss") { await runtime.executor.sessionLost }

        if recoversDuringAttempt {
            await transport.recover()
            try await waitUntil("second recovery") { await !runtime.executor.sessionLost }
        }
        if advertisementFails { await transport.failNextPublication() }
        await transport.releasePublication()
        if !recoversDuringAttempt {
            try await waitUntil("failed attempt") { await runtime.executor.outboundContinuation == nil }
            #expect(await runtime.state() == .reconnecting)
            await transport.recover()
        }
        try await waitUntil("recovered session") { await runtime.state() == .running }
        #expect(await transport.lifecycle.filter { $0 == "start" }.count == 1)
        // A failed advertisement counts only if the session was not lost.
        let failedAttempts = recoversDuringAttempt && advertisementFails ? 1 : 0
        #expect(await runtime.diagnosticsSnapshot().transportFailures == 2 + failedAttempts)
        await runtime.stop()
    }
}
