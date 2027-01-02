// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire
import Testing
@_spi(AxolotyExperimental) @testable import Axoloty

private let owner = UUID16(parsing: "00000000-0000-4000-8000-000000000601")!
private let other = UUID16(parsing: "00000000-0000-4000-8000-000000000602")!
private let third = UUID16(parsing: "00000000-0000-4000-8000-000000000603")!
private let local = UUID16(parsing: "00000000-0000-4000-8000-000000000604")!

/// A runtime with one object slot and a clock that only the test moves.
private struct SmallHost {
    let clock: PresenceTestClock
    let runtime: AxolotyRuntime
    let transport = TestTransport(wireProfile: .axoloty1CBOR)
    let advertises: RuntimeEventStream

    init(startMS: UInt64 = 0) async throws {
        clock = PresenceTestClock(nowMS: startMS)
        var builder = try presenceBuilder(capacities: RuntimeCapacities(protocolMaximumObjects: 1))
        advertises = try builder.events(matching: .family(.advertise), buffering: .fail(capacity: 32))
        runtime = AxolotyRuntime(
            definition: try builder.finish(), transport: transport,
            presence: RuntimePresenceEnvironment(clock: clock.clock)
        )
        try await runtime.start()
    }

    func announce(_ source: UUID16, leaseMS: Int = 45_000, epoch: Int = 1) async throws {
        try #require(await runtime.receive(
            presenceAdvertiseFrame(source, leaseMS: leaseMS, ownerEpoch: epoch)
        ) == .accepted)
    }

    func announceUnleased(_ source: UUID16) async throws {
        let payload = try RuntimeWirePayload.advertiseEnvelope(object: presenceObject(source), profile: .axoloty1CBOR)
        try #require(await runtime.receive(.profile(route: route(.advertise, source), payload: payload, nowMS: 1))
            == .accepted)
    }

    func withdraw(_ source: UUID16) async throws {
        let payload = try RuntimeWirePayload.deadvertise(uuid: source, profile: .axoloty1CBOR)
        try #require(await runtime.receive(.profile(route: route(.deadvertise, source), payload: payload, nowMS: 1))
            == .accepted)
    }

    /// Takes the only slot for an object of this runtime.
    func takeSlot() async throws {
        try #require(await runtime.advertise(objectID: local, object: try presenceObject(local), leaseMS: 45_000)
            == .accepted)
    }

    func freeSlot() async throws {
        let payload = try RuntimeWirePayload.deadvertise(uuid: local, profile: .axoloty1CBOR)
        try #require(await runtime.publish(.deadvertise(payload)) == .accepted)
    }

    /// Stops the runtime and returns what it reported.
    func finish() async -> (expiries: [RuntimePresenceExpiry], reports: [Bool?]) {
        let stream = await runtime.presenceExpiries()
        await runtime.close()
        var expiries: [RuntimePresenceExpiry] = []
        for await expiry in stream { expiries.append(expiry) }
        var reports: [Bool?] = []
        for await event in advertises where event.context.provenance == .transport {
            reports.append(event.context.reportsExpiry)
        }
        return (expiries, reports)
    }

    private func route(_ capability: ProtocolCapability, _ source: UUID16) throws -> String {
        try CoatyRoute.route(
            for: ProtocolRoutingKey(capability: capability, sourceID: source), namespace: "presence",
            eventTypeFilter: capability == .advertise ? Array("IoSource".utf8) : nil, profile: .axoloty1CBOR
        )
    }
}

private func expiry(_ source: UUID16, at time: UInt32) -> RuntimePresenceExpiry {
    RuntimePresenceExpiry(sourceID: source, objectID: source, atMS: time)
}

extension AxolotyRuntimeTests {
    @Test("a queued refresh supersedes an expiry even when later renewals are silent",
          arguments: [UInt64(0), UInt64(UInt32.max) - 950])
    func queuedRefreshAfterExpiry(start: UInt64) async throws {
        let clock = PresenceTestClock(nowMS: start)
        let transport = TestTransport(wireProfile: .axoloty1CBOR)
        var builder = try presenceBuilder()
        let announcements = try builder.events(matching: .family(.advertise))
        let runtime = AxolotyRuntime(
            definition: try builder.finish(), transport: transport,
            nowMS: clock.clock.nowMS, sleepUntilMS: clock.clock.sleepUntilMS
        )
        try await runtime.start()
        defer { await runtime.close() }
        var events = announcements.makeAsyncIterator()
        var expiries = await runtime.presenceExpiries().makeAsyncIterator()
        await transport.deliver(try presenceAdvertiseFrame(owner, nowMS: UInt32(truncatingIfNeeded: start)))
        let first = try await nextValue(&events, timeout: .seconds(5))
        #expect(first.context.isTracked == true)

        // Hold one stamped frame in the transport receive queue until the tick has run.
        let queue = AsyncStream<RuntimeInboundFrame>.makeStream(bufferingPolicy: .bufferingOldest(1))
        clock.advance(to: start + 900)
        queue.continuation.yield(try presenceAdvertiseFrame(owner, nowMS: UInt32(truncatingIfNeeded: start + 900)))
        queue.continuation.finish()
        try await clock.tick(at: start + 1_000)
        let ended = try await nextValue(&expiries, timeout: .seconds(5))
        for await frame in queue.stream { await transport.deliver(frame) }
        let refreshed = try await nextValue(&events, timeout: .seconds(5))
        #expect(refreshed.context.isTracked == true)
        #expect(Int32(bitPattern: ended.atMS &- refreshed.context.receiptTimeMS) <= 0)

        // A later renewal is silent. A new object proves the queue drained
        // and that a newer receipt keeps its own timestamp.
        try await clock.tick(at: start + 1_100)
        let later = UInt32(truncatingIfNeeded: start + 1_100)
        await transport.deliver(try presenceAdvertiseFrame(owner, nowMS: later))
        await transport.deliver(try presenceAdvertiseFrame(other, nowMS: later))
        let next = try await nextValue(&events, timeout: .seconds(5))
        #expect(next.context.sourceID == other)
        #expect(next.context.receiptTimeMS == later)
    }

    @Test("a queued Advertise and its Deadvertise keep their order after an expiry", .timeLimit(.minutes(1)))
    func queuedWithdrawalAfterExpiry() async throws {
        let clock = PresenceTestClock(nowMS: 0)
        var builder = try presenceBuilder()
        let announcements = try builder.events(matching: .family(.advertise))
        let withdrawals = try builder.events(matching: .family(.deadvertise))
        let runtime = AxolotyRuntime(
            definition: try builder.finish(), transport: TestTransport(wireProfile: .axoloty1CBOR),
            nowMS: clock.clock.nowMS, sleepUntilMS: clock.clock.sleepUntilMS
        )
        try await runtime.start()
        defer { await runtime.close() }
        var advertised = announcements.makeAsyncIterator()
        var withdrawn = withdrawals.makeAsyncIterator()
        var expiries = await runtime.presenceExpiries().makeAsyncIterator()
        func withdraw(_ source: UUID16, nowMS: UInt32) async throws -> UInt32 {
            let route = try CoatyRoute.route(
                for: ProtocolRoutingKey(capability: .deadvertise, sourceID: source), namespace: "presence",
                eventTypeFilter: nil, profile: .axoloty1CBOR
            )
            let payload = try RuntimeWirePayload.deadvertise(uuid: source, profile: .axoloty1CBOR)
            try #require(await runtime.receive(.profile(route: route, payload: payload, nowMS: nowMS)) == .accepted)
            return try await nextValue(&withdrawn, timeout: .seconds(5)).context.receiptTimeMS
        }
        func announce(_ source: UUID16, nowMS: UInt32) async throws -> UInt32 {
            try #require(await runtime.receive(presenceAdvertiseFrame(source, nowMS: nowMS)) == .accepted)
            return try await nextValue(&advertised, timeout: .seconds(5)).context.receiptTimeMS
        }

        // Another peer expires while both frames of the owner wait with earlier times.
        #expect(try await announce(other, nowMS: 0) == 0)
        try await clock.tick(at: 1_000)
        #expect(try await nextValue(&expiries, timeout: .seconds(5)).atMS == 1_000)
        let shown = try await announce(owner, nowMS: 900)
        let gone = try await withdraw(owner, nowMS: 950)
        #expect(shown == 1_000)
        #expect(Int32(bitPattern: gone &- shown) > 0)
        // A new Advertise behind the withdrawal ties with it and wins.
        let again = try await announce(owner, nowMS: 960)
        #expect(Int32(bitPattern: gone &- again) <= 0)
        // The next removal is later again, and a time past the bound is kept.
        let goneAgain = try await withdraw(owner, nowMS: 970)
        #expect(Int32(bitPattern: goneAgain &- again) > 0)
        #expect(try await announce(owner, nowMS: 2_000) == 2_000)
        #expect(try await withdraw(owner, nowMS: 2_000) == 2_000)
    }

    @Test("the ordered reader keeps the original receipt times", .timeLimit(.minutes(1)))
    func expiryOrderingPreservesOtherReceipts() async throws {
        let host = try await SmallHost()
        defer { await host.runtime.close() }
        try await host.announce(owner, leaseMS: 1_000)
        try await host.clock.tick(at: 1_000)
        try await host.runtime.withOrderedReader(objectTypes: ["coaty.IoSource"]) { reader in
            await host.transport.deliver(try presenceAdvertiseFrame(owner, nowMS: 900))
            let batch = try await reader.next()
            #expect(batch?.event?.context.receiptTimeMS == 900)
            #expect(batch?.commitMS == 1_000)
            try await host.withdraw(owner)
            let removal = try await reader.next()
            #expect(removal?.event?.context.receiptTimeMS == 1)
        }
    }

    // MARK: - Leases of peer objects without a slot (#1371)

    @Test("a displaced peer is reported once it is lost and never while it refreshes", arguments: [false, true])
    func displacedPeerLease(healthy: Bool) async throws {
        let host = try await SmallHost()
        try await host.announce(owner)
        for time: UInt64 in stride(from: 10_000, through: 40_000, by: 10_000) {
            try await host.clock.tick(at: time)
            if healthy { try await host.announce(owner) }
        }
        host.clock.advance(to: 44_990)
        try await host.takeSlot()
        #expect(await host.runtime.peerTrackingSnapshot()?.objects.isEmpty == true)
        try await host.clock.tick(at: 55_000)
        if healthy { try await host.announce(owner) }
        // Without the refresh at 55,000 ms, the lease of 40,000 ms ends at 85,000 ms.
        try await host.clock.tick(at: 90_000)
        let (expiries, reports) = await host.finish()
        #expect(expiries == (healthy ? [] : [expiry(owner, at: 55_000)]))
        #expect(reports == (healthy ? [true, true] : [true]))
    }

    @Test("a peer that never had a slot is reported when its refreshes end", arguments: [1, 2])
    func untrackedPeerLease(laterEpoch: Int) async throws {
        let host = try await SmallHost()
        try await host.takeSlot()
        try await host.announce(owner, leaseMS: 1_000)
        try await host.clock.tick(at: 900)
        // A new start of the owner renews the kept lease like a refresh.
        try await host.announce(owner, leaseMS: 1_000, epoch: laterEpoch)
        try await host.clock.tick(at: 1_850)
        #expect(await host.runtime.executor.peerLeases.isEmpty == false)
        try await host.clock.tick(at: 1_900)
        #expect(await host.runtime.executor.peerLeases.isEmpty)
        try await host.clock.tick(at: 5_000)
        let (expiries, reports) = await host.finish()
        #expect(expiries == [expiry(owner, at: 1_900)])
        #expect(reports == [true, true])
    }

    @Test("a withdrawal and an Advertise without a lease end the record silently", arguments: [false, true])
    func untrackedPeerLeaseEnds(withdraws: Bool) async throws {
        let host = try await SmallHost()
        try await host.takeSlot()
        try await host.announce(owner, leaseMS: 1_000)
        if withdraws { try await host.withdraw(owner) } else { try await host.announceUnleased(owner) }
        #expect(await host.runtime.executor.peerLeases.isEmpty)
        try await host.clock.tick(at: 5_000)
        let (expiries, reports) = await host.finish()
        #expect(expiries.isEmpty)
        #expect(reports == (withdraws ? [true] : [true, false]))
    }

    @Test("a peer that gets a slot again is reported once")
    func regainedSlotReportsOnce() async throws {
        let host = try await SmallHost()
        try await host.announce(owner, leaseMS: 1_000)
        try await host.takeSlot()
        try await host.freeSlot()
        try await host.clock.tick(at: 500)
        try await host.announce(owner, leaseMS: 1_000)
        #expect(await host.runtime.executor.peerLeases.isEmpty)
        #expect(await host.runtime.peerTrackingSnapshot()?.objects.map(\.sourceID) == [owner])
        try await host.clock.tick(at: 1_450)
        try await host.clock.tick(at: 1_500)
        try await host.clock.tick(at: 5_000)
        #expect(await host.finish().expiries == [expiry(owner, at: 1_500)])
    }

    @Test("a reconnect gives every lease its full time again")
    func reconnectRestartsPeerLeases() async throws {
        let host = try await SmallHost()
        try await host.takeSlot()
        try await host.announce(owner, leaseMS: 1_000)
        try await host.clock.tick(at: 900)
        await host.runtime.reconnect()
        #expect(await host.runtime.state() == .running)
        try await waitForPresence("the presence timer") { host.clock.sleepingUntil != nil }
        try await host.clock.tick(at: 1_850)
        #expect(await host.runtime.executor.peerLeases.isEmpty == false)
        try await host.clock.tick(at: 1_900)
        #expect(await host.finish().expiries == [expiry(owner, at: 1_900)])
    }

    @Test("a full lease table says so, and keeps the leases that it has")
    func fullPeerLeaseTable() async throws {
        let host = try await SmallHost()
        await host.runtime.executor.limitPeerLeasesForTesting(to: 1)
        try await host.takeSlot()
        try await host.announce(owner, leaseMS: 1_000)
        try await host.announce(other, leaseMS: 1_000)
        // A renewal needs no new place.
        try await host.announce(owner, leaseMS: 1_000)
        try await host.clock.tick(at: 1_000)
        // The place is free again.
        try await host.announce(third, leaseMS: 1_000)
        try await host.clock.tick(at: 2_000)
        let (expiries, reports) = await host.finish()
        #expect(expiries == [expiry(owner, at: 1_000), expiry(third, at: 2_000)])
        #expect(reports == [true, false, true, true])
    }

    @Test("a peer that loses its slot keeps its lease when the other places are taken", arguments: [1, 0])
    func displacedIntoFullPeerLeaseTable(reserve: Int) async throws {
        let host = try await SmallHost()
        await host.runtime.executor.limitPeerLeasesForTesting(to: 1, reserve: reserve)
        try await host.announce(owner, leaseMS: 1_000)
        try await host.announce(other, leaseMS: 1_000)
        // The runtime said that it reports the end of the owner's lease.
        try await host.takeSlot()
        try await host.announce(third, leaseMS: 1_000)
        try await host.clock.tick(at: 1_000)
        #expect(await host.runtime.diagnosticsSnapshot().presenceExpiriesDropped == (reserve == 1 ? 0 : 1))
        let (expiries, reports) = await host.finish()
        #expect(expiries.count == 1 + reserve)
        #expect(expiries.contains(expiry(other, at: 1_000)))
        #expect(expiries.contains(expiry(owner, at: 1_000)) == (reserve == 1))
        #expect(reports == [true, true, false])
    }

    @Test("leases that end in one tick are reported with the oldest first")
    func peerLeasesEndingTogether() async throws {
        let host = try await SmallHost()
        try await host.takeSlot()
        try await host.announce(other, leaseMS: 2_000)
        try await host.announce(owner, leaseMS: 1_000)
        try await host.clock.tick(at: 2_500)
        #expect(await host.finish().expiries == [expiry(owner, at: 2_500), expiry(other, at: 2_500)])
    }

    @Test("a stop discards the kept leases without a report")
    func stopDiscardsPeerLeases() async throws {
        let host = try await SmallHost()
        try await host.takeSlot()
        try await host.announce(owner, leaseMS: 1_000)
        #expect(await host.finish().expiries.isEmpty)
        #expect(await host.runtime.executor.peerLeases.isEmpty)
    }

    @Test("leases end in order when the 32-bit clock wraps")
    func wrappingPeerLeases() async throws {
        let start = UInt64(UInt32.max) - 499
        let host = try await SmallHost(startMS: start)
        try await host.takeSlot()
        try await host.announce(owner, leaseMS: 2_000)
        try await host.announce(other, leaseMS: 1_000)
        try await host.clock.tick(at: start + 950)
        #expect(await host.runtime.executor.peerLeases.contains(.init(sourceID: other, objectID: other)))
        try await host.clock.tick(at: start + 1_000)
        try await host.clock.tick(at: start + 2_000)
        #expect(await host.finish().expiries == [expiry(other, at: 500), expiry(owner, at: 1_500)])
    }

    @Test("without presence the runtime reports no lease")
    func leaseWithoutPresence() async throws {
        var builder = try RuntimeBuilder(sourceID: .zero, namespace: "presence")
        let events = try builder.events(matching: .family(.advertise), buffering: .fail(capacity: 4))
        let runtime = AxolotyRuntime(
            definition: try builder.finish(), transport: TestTransport(wireProfile: .axoloty1CBOR)
        )
        try await runtime.start()
        #expect(await runtime.receive(try presenceAdvertiseFrame(owner)) == .accepted)
        await runtime.close()
        var iterator = events.makeAsyncIterator()
        let context = try #require(await iterator.next()).context
        #expect(context.isTracked == true)
        #expect(context.reportsExpiry == false)
    }
}

private extension ProtocolExecutor {
    func limitPeerLeasesForTesting(to capacity: Int, reserve: Int = 0) {
        peerLeases = RuntimePeerLeases(capacity: capacity, reserve: reserve)
    }
}
