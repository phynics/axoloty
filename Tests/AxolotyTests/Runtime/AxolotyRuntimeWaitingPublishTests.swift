// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
import AxolotyTestSupport
import AxolotyWire
import Testing

private func message(_ number: Int) -> RuntimeOneWayOperation {
    .channel(identifier: "c\(number)", payload: Array(#"{"privateData":{"n":\#(number)}}"#.utf8))
}

/// A runtime whose only dispatch place is taken by a send that does not end.
private struct FullRuntime {
    let transport = TestTransport()
    let runtime: AxolotyRuntime

    init(dispatch: Int = 1) async throws {
        let builder = try RuntimeBuilder(
            sourceID: .zero, namespace: "test", capacities: try RuntimeCapacities(dispatch: dispatch)
        )
        runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        await transport.blockNextPublication()
        for number in 0..<dispatch { try #require(await runtime.publish(message(number)) == .accepted) }
        let transport = transport
        try await waitUntil("the send is blocked") { await transport.waitingForPublication() }
        try #require(await runtime.publish(message(99)) == .rejected(.capacityExceeded))
    }

    /// Starts a publication that waits, after the ones that wait already.
    func wait(_ number: Int, atMost limit: Duration = .seconds(20)) async throws -> Task<RuntimeReceipt, Never> {
        let runtime = runtime
        let before = await runtime.executor.publicationWaiters.count
        let task = Task { await runtime.publish(message(number), waitingAtMost: limit) }
        try await waitUntil("publication \(number) waits") {
            await runtime.executor.publicationWaiters.count == before + 1
        }
        return task
    }

    func sentIdentifiers() async -> [String] {
        await transport.publications().map { String($0.route.split(separator: "/")[3].dropFirst(4)) }
    }
}

extension AxolotyRuntimeTests {
    // MARK: - Publications that wait for room

    @Test("waiting publications are sent in their order when there is room")
    func waitingPublishOrder() async throws {
        let full = try await FullRuntime(dispatch: 3)
        var waits: [Task<RuntimeReceipt, Never>] = []
        for number in 3..<6 { waits.append(try await full.wait(number)) }
        await full.transport.releasePublication()
        for wait in waits { #expect(await wait.value == .accepted) }
        try await waitUntil("all are sent") { await full.transport.publications().count == 6 }
        #expect(await full.sentIdentifiers() == (0..<6).map { "c\($0)" })
        // With room, nothing waits.
        #expect(await full.runtime.publish(message(6), waitingAtMost: .zero) == .accepted)
        await full.runtime.close()
    }

    @Test("a waiting publication ends at its time limit and is not sent")
    func waitingPublishTimeLimit() async throws {
        let full = try await FullRuntime()
        #expect(await full.runtime.publish(message(1), waitingAtMost: .zero) == .rejected(.capacityExceeded))
        let start = ContinuousClock.now
        #expect(await full.runtime.publish(
            message(2), waitingAtMost: .milliseconds(200)
        ) == .rejected(.capacityExceeded))
        #expect(ContinuousClock.now - start >= .milliseconds(200))
        #expect(await full.runtime.diagnosticsSnapshot().dispatchSaturation == 3)
        await full.transport.releasePublication()
        #expect(await full.runtime.publish(message(3), waitingAtMost: .seconds(20)) == .accepted)
        try await waitUntil("the later one is sent") { await full.transport.publications().count == 2 }
        #expect(await full.sentIdentifiers() == ["c0", "c3"])
        await full.runtime.close()
    }

    @Test("a cancelled wait ends at once and the next publication moves up")
    func waitingPublishCancellation() async throws {
        let full = try await FullRuntime(dispatch: 2)
        let cancelled = try await full.wait(2)
        let next = try await full.wait(3)
        cancelled.cancel()
        #expect(await cancelled.value == .rejected(.capacityExceeded))
        await full.transport.releasePublication()
        #expect(await next.value == .accepted)
        try await waitUntil("the others are sent") { await full.transport.publications().count == 3 }
        #expect(await full.sentIdentifiers() == ["c0", "c1", "c3"])

        let runtime = full.runtime
        let early = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return await runtime.publish(message(4), waitingAtMost: .seconds(20))
        }
        #expect(await early.value == .rejected(.capacityExceeded))
        await runtime.close()
    }

    @Test("no more publications wait than the queue has places")
    func waitingPublishBound() async throws {
        let full = try await FullRuntime(dispatch: 2)
        let waits = [try await full.wait(2), try await full.wait(3)]
        #expect(await full.runtime.publish(message(4), waitingAtMost: .seconds(20)) == .rejected(.capacityExceeded))
        await full.transport.releasePublication()
        for wait in waits { #expect(await wait.value == .accepted) }
        await full.runtime.close()
    }

    @Test("a stop ends the wait")
    func waitingPublishStop() async throws {
        let full = try await FullRuntime()
        let wait = try await full.wait(1)
        let runtime = full.runtime
        let stop = Task { await runtime.stop() }
        guard case .rejected(.notRunning) = await wait.value else {
            Issue.record("the publication was not refused")
            return
        }
        await full.transport.releasePublication()
        await stop.value
        guard case .rejected(.notRunning) = await runtime.publish(message(2), waitingAtMost: .seconds(20)) else {
            Issue.record("a stopped runtime made the publication wait")
            return
        }
        await runtime.close()
    }

    @Test("a waiting publication survives a reconnect")
    func waitingPublishReconnect() async throws {
        let full = try await FullRuntime(dispatch: 1)
        let runtime = full.runtime
        let first = try await full.wait(1)
        await full.transport.failNextPublication()
        await full.transport.releasePublication()
        // The queue for the time of the reconnect takes it.
        #expect(await first.value == .accepted)
        try await waitUntil("the send failed") { await runtime.state() == .reconnecting }
        let second = try await full.wait(2)
        await runtime.reconnect()
        #expect(await second.value == .accepted)
        try await waitUntil("all are sent") { await full.transport.publications().count == 3 }
        #expect(await full.sentIdentifiers() == ["c0", "c1", "c2"])
        await runtime.close()
    }

    @Test("a waiting publication also waits for the byte budget")
    func waitingPublishByteBudget() async throws {
        let limits = try RuntimeHostedLimits(maximumPayloadBytes: 8 * 1_024 * 1_024)
        let builder = try RuntimeBuilder(
            sourceID: .zero, namespace: "test",
            capacities: try RuntimeCapacities(hosted: limits, base: RuntimeCapacities())
        )
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport())
        try await runtime.start()
        let budget = try #require(await runtime.executor.outboundBudget)
        var leases = try (0..<limits.maximumRetainedFrames).map { _ in try budget.reserve(1) }
        let wait = Task { await runtime.publish(message(1), waitingAtMost: .seconds(20)) }
        try await waitUntil("the publication waits") { await runtime.executor.publicationWaiters.count == 1 }
        leases.removeAll()
        #expect(await wait.value == .accepted)
        await runtime.close()
    }

    @Test("a typed publication waits, and reports the full queue")
    func waitingTypedPublish() async throws {
        // An Advertise takes two places: one for its core type, one for its object type.
        let full = try await FullRuntime(dispatch: 2)
        let contract = try RuntimeObjectContract<[String: String]>(objectType: "com.example.Probe", object: .json())
        let object = [
            "objectId": "ab000000-0000-4000-8000-0000000000c1", "coreType": "CoatyObject",
            "objectType": "com.example.Probe", "name": "probe",
        ]
        await #expect(throws: RuntimePublicationError.notAdmitted(
            RuntimeAdmissionError(receipt: .rejected(.capacityExceeded))
        )) {
            try await full.runtime.publish(contract.advertisement(object), waitingAtMost: .milliseconds(20))
        }
        await #expect(throws: RuntimePublicationError.self) {
            try await full.runtime.publish(contract.advertisement([:]), waitingAtMost: .seconds(20))
        }
        await full.transport.releasePublication()
        try await full.runtime.publish(contract.advertisement(object), waitingAtMost: .seconds(20))
        await full.runtime.close()

        // With one place, it can never fit, so it is refused before the time is over.
        let small = try await FullRuntime(dispatch: 1)
        let start = ContinuousClock.now
        await #expect(throws: RuntimePublicationError.notAdmitted(
            RuntimeAdmissionError(receipt: .rejected(.capacityExceeded))
        )) {
            await small.transport.releasePublication()
            try await small.runtime.publish(contract.advertisement(object), waitingAtMost: .seconds(20))
        }
        #expect(ContinuousClock.now - start < .seconds(20))
        await small.runtime.close()
    }
}
