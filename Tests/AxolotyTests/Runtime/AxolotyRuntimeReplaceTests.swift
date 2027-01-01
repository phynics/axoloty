// Copyright (c) 2027 Atakan DULKER. Licensed under the MIT License.

@testable import Axoloty
import AxolotyTestSupport
import AxolotyWire
import Testing

private let objectID = UUID16(parsing: "00000000-0000-4000-8000-000000000501")!
private let otherID = UUID16(parsing: "00000000-0000-4000-8000-000000000502")!

/// An object whose own type gives each Advertise two routes.
private func thing(
    _ name: String, id: UUID16 = objectID, profile: WireProfile = .axoloty1CBOR
) throws -> [UInt8] {
    let json = #"{"objectId":"\#(CoatyRoute.uuidString(id))","coreType":"CoatyObject","objectType":"com.example.Thing","name":"\#(name)"}"#
    return try RuntimeEnvelopeCodec(profile: profile, maximumPayloadBytes: 1 << 20).encodeObject(Array(json.utf8))
}

private func envelope(_ object: [UInt8], profile: WireProfile = .axoloty1CBOR) throws -> [UInt8] {
    try RuntimeWirePayload.advertiseEnvelope(object: object, profile: profile)
}

private func presenceRuntime(
    _ transport: TestTransport, clock: PresenceTestClock = PresenceTestClock(), capacities: RuntimeCapacities? = nil
) throws -> AxolotyRuntime {
    AxolotyRuntime(
        definition: try presenceBuilder(capacities: capacities).finish(), transport: transport,
        presence: RuntimePresenceEnvironment(clock: clock.clock, ownerEpoch: 7)
    )
}

private func kinds(_ messages: [RuntimeOutboundMessage]) -> [String] {
    messages.map { String($0.route.split(separator: "/")[3].prefix(3)) }
}

extension AxolotyRuntimeTests {
    // MARK: - Replacement of an advertised object

    @Test("a replacement withdraws the old bytes and advertises the new ones", arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func replaceUnleased(profile: WireProfile) async throws {
        let transport = TestTransport(wireProfile: profile)
        let runtime = AxolotyRuntime(definition: try makeDefinition(), transport: transport)
        let old = try envelope(thing("old", profile: profile), profile: profile)
        let new = try thing("new", profile: profile)
        #expect(await runtime.replace(objectID: objectID, object: new) == .rejected(.notRunning(.stopped)))
        try await runtime.start()
        #expect(await runtime.publish(.advertise(old)) == .accepted)
        // The gap that replace closes: new bytes are refused while the old ones stand.
        #expect(await runtime.publish(.advertise(try envelope(new, profile: profile))) == .rejected(.protocol(.duplicate)))

        #expect(await runtime.replace(objectID: objectID, object: new) == .accepted)
        try await waitUntil("the replacement is sent") { await transport.publications().count == 5 }
        let sent = await transport.publications()
        #expect(kinds(sent) == ["ADV", "ADV", "DAD", "ADV", "ADV"])
        #expect(sent[2].payload == (try RuntimeWirePayload.deadvertise(uuid: objectID, profile: profile)))
        #expect(try sent[3...].allSatisfy { $0.payload == (try envelope(new, profile: profile)) })

        // An object that is not held is only advertised.
        #expect(await runtime.replace(objectID: otherID, object: try thing("other", id: otherID, profile: profile)) == .accepted)
        try await waitUntil("the other object is sent") { await transport.publications().count == 7 }
        #expect(kinds(await transport.publications()).suffix(2) == ["ADV", "ADV"])
        await runtime.close()
        #expect(await runtime.replace(objectID: objectID, object: new) == .rejected(.notRunning(.closed)))
    }

    @Test("a leased replacement keeps the owner epoch and refreshes the new bytes")
    func replaceLeased() async throws {
        let transport = TestTransport(wireProfile: .axoloty1CBOR)
        let clock = PresenceTestClock()
        let runtime = try presenceRuntime(transport, clock: clock)
        try await runtime.start()
        #expect(await runtime.advertise(objectID: objectID, object: try thing("old"), leaseMS: 1_000) == .accepted)
        // A withdrawal skips the queued messages of its object, so the old bytes go out first.
        try await waitUntil("the old object is sent") { await transport.publications().count == 2 }
        #expect(await runtime.replace(objectID: objectID, object: try thing("new"), leaseMS: 1_000) == .accepted)
        // The same declaration again sends nothing.
        #expect(await runtime.replace(objectID: objectID, object: try thing("new"), leaseMS: 1_000) == .accepted)
        try await waitUntil("the replacement is sent") { await transport.publications().count == 5 }
        #expect(kinds(await transport.publications()) == ["ADV", "ADV", "DAD", "ADV", "ADV"])
        let new = try RuntimeWirePayload.advertiseEnvelope(
            object: try thing("new"), leaseMS: 1_000, ownerEpoch: 7, profile: .axoloty1CBOR
        )
        #expect(await transport.publications().last?.payload == new)

        try await clock.tick(at: 250)
        try await waitUntil("a refresh is sent") { await transport.publications().count == 7 }
        #expect(await transport.publications().suffix(2).allSatisfy { $0.payload == new })

        // Without a lease, the runtime stops its refresh of the object.
        #expect(await runtime.replace(objectID: objectID, object: try thing("unleased")) == .accepted)
        #expect(await runtime.executor.localPresence.isEmpty)
        await runtime.close()
    }

    @Test("a leased replacement that a connection loss interrupts is sent right after the reconnect")
    func replaceAcrossReconnect() async throws {
        let transport = TestTransport(wireProfile: .axoloty1CBOR)
        let clock = PresenceTestClock()
        let runtime = try presenceRuntime(transport, clock: clock)
        try await runtime.start()
        #expect(await runtime.advertise(objectID: objectID, object: try thing("old"), leaseMS: 45_000) == .accepted)
        try await waitUntil("the old object is sent") { await transport.publications().count == 2 }
        await transport.failNextPublication()
        #expect(await runtime.replace(objectID: objectID, object: try thing("new"), leaseMS: 45_000) == .accepted)
        try await waitUntil("the connection is lost") { await runtime.state() == .reconnecting }
        await runtime.reconnect()
        #expect(await runtime.state() == .running)
        // The replay sends the withdrawal. The new bytes must not wait for the
        // next refresh, which is 10 seconds away: they follow at the next tick.
        try await waitForPresence("the presence timer") { clock.sleepingUntil != nil }
        try await clock.tick(at: 50)
        try await waitUntil("the replacement is sent") { await transport.publications().count == 5 }
        #expect(kinds(await transport.publications()) == ["ADV", "ADV", "DAD", "ADV", "ADV"])
        await runtime.close()
    }

    @Test("a peer sees the new bytes and keeps one record")
    func replaceSeenByPeer() async throws {
        let transport = TestTransport(wireProfile: .axoloty1CBOR)
        let runtime = try presenceRuntime(transport)
        try await runtime.start()
        let peerTransport = TestTransport(wireProfile: .axoloty1CBOR)
        let builder = try RuntimeBuilder(sourceID: otherID, namespace: "presence", presence: try RuntimePresenceConfiguration())
        let peer = AxolotyRuntime(
            definition: try builder.finish(), transport: peerTransport,
            presence: RuntimePresenceEnvironment(clock: PresenceTestClock().clock)
        )
        try await peer.start()
        #expect(await runtime.advertise(objectID: objectID, object: try thing("old"), leaseMS: 45_000) == .accepted)
        try await waitUntil("the old object is sent") { await transport.publications().count == 2 }
        #expect(await runtime.replace(objectID: objectID, object: try thing("new"), leaseMS: 45_000) == .accepted)
        try await waitUntil("all frames are sent") { await transport.publications().count == 5 }
        var receipts: [RuntimeReceipt] = []
        for message in await transport.publications() {
            receipts.append(await peer.receive(.profile(route: message.route, payload: message.payload, nowMS: 1)))
        }
        #expect(receipts[2] == .accepted && receipts[3] == .accepted)
        #expect(await peer.conformanceObservation().state.activeObjectIDs == [objectID])
        await peer.close()
        await runtime.close()
    }

    @Test("a replacement without room changes nothing", arguments: [UInt32?.none, 45_000])
    func replaceWithoutRoom(leaseMS: UInt32?) async throws {
        let transport = TestTransport(wireProfile: .axoloty1CBOR)
        let runtime = try presenceRuntime(transport, capacities: try RuntimeCapacities(dispatch: 3))
        try await runtime.start()
        #expect(await runtime.replace(objectID: objectID, object: try thing("old"), leaseMS: leaseMS) == .accepted)
        try await waitUntil("the old object is sent") { await transport.publications().count == 2 }
        // One of the three places that a replacement needs is taken.
        await transport.blockNextPublication()
        #expect(await runtime.publish(.channel(identifier: "c", payload: [0xA0])) == .accepted)
        try await waitUntil("the send is blocked") { await transport.waitingForPublication() }

        let new = try thing("new")
        #expect(await runtime.replace(objectID: objectID, object: new, leaseMS: leaseMS) == .rejected(.capacityExceeded))
        #expect(await runtime.replace(
            objectID: objectID, object: new, leaseMS: leaseMS, waitingAtMost: .milliseconds(50)
        ) == .rejected(.capacityExceeded))

        let waiting = Task {
            await runtime.replace(objectID: objectID, object: new, leaseMS: leaseMS, waitingAtMost: .seconds(20))
        }
        try await waitUntil("the replacement waits") { await runtime.executor.publicationWaiters.count == 1 }
        #expect(await transport.publications().count == 2)
        await transport.releasePublication()
        #expect(await waiting.value == .accepted)
        try await waitUntil("the replacement is sent") { await transport.publications().count == 6 }
        // The withdrawal shows that the refused tries left the old object in place.
        #expect(kinds(await transport.publications()) == ["ADV", "ADV", "CHN", "DAD", "ADV", "ADV"])
        await runtime.close()
    }

    @Test("a refused replacement leaves the old object advertised")
    func replaceRefusals() async throws {
        let transport = TestTransport(wireProfile: .axoloty1CBOR)
        let identity = try RuntimeIdentity(id: otherID, name: "me")
        let builder = try RuntimeBuilder(
            identity: identity, namespace: "presence",
            capacities: try RuntimeCapacities(dispatch: 2, protocolMaximumPayloadBytes: 256),
            presence: try RuntimePresenceConfiguration()
        )
        let runtime = AxolotyRuntime(
            definition: try builder.finish(), transport: transport,
            presence: RuntimePresenceEnvironment(clock: PresenceTestClock().clock)
        )
        try await runtime.start()
        #expect(await runtime.advertise(objectID: objectID, object: try thing("old"), leaseMS: 45_000) == .accepted)
        func replace(_ object: [UInt8], id: UUID16 = objectID, leaseMS: UInt32? = 45_000) async -> RuntimeReceipt {
            await runtime.replace(objectID: id, object: object, leaseMS: leaseMS, waitingAtMost: .seconds(20))
        }
        // None of these waits, because waiting does not help.
        #expect(await replace(try thing("new", id: otherID)) == .rejected(.malformedPayload))
        #expect(await replace(try thing("new", id: otherID), id: otherID) == .rejected(.protocol(.duplicate)))
        #expect(await replace([0xA0]) == .rejected(.malformedPayload))
        #expect(await replace(try thing("new"), leaseMS: 999) == .rejected(.malformedPayload))
        #expect(await replace(try thing(String(repeating: "x", count: 300))) == .rejected(.capacityExceeded))
        // The queue never has the three places that this object needs.
        #expect(await replace(try thing("new")) == .rejected(.capacityExceeded))
        #expect(await runtime.executor.localPresence.contains { $0.objectID == objectID })
        #expect(await transport.publications().contains { $0.route.contains("/DAD/") } == false)
        await runtime.close()

        let plain = AxolotyRuntime(definition: try makeDefinition(), transport: TestTransport(wireProfile: .axoloty1CBOR))
        try await plain.start()
        #expect(await plain.replace(objectID: objectID, object: try thing("new"), leaseMS: 45_000)
            == .rejected(.protocol(.unsupportedCapability)))
        await plain.close()
    }

    @Test("a hosted replacement waits for bytes of both messages", arguments: [UInt32?.none, 45_000])
    func replaceHostedBudget(leaseMS: UInt32?) async throws {
        let transport = TestTransport(wireProfile: .axoloty1CBOR)
        let hosted = try RuntimeHostedLimits(
            maximumPayloadBytes: 4_096, maximumRetainedFrames: 8, maximumRetainedBytes: 6_144
        )
        let runtime = try presenceRuntime(
            transport, capacities: RuntimeCapacities(hosted: hosted, base: try RuntimeCapacities())
        )
        try await runtime.start()
        #expect(await runtime.replace(objectID: objectID, object: try thing("old"), leaseMS: leaseMS) == .accepted)
        try await waitUntil("the old object is sent") { await transport.publications().count == 2 }
        await transport.blockNextPublication()
        let text = Array(#"{"privateData":{"text":"\#(String(repeating: "x", count: 4_000))"}}"#.utf8)
        let codec = RuntimeEnvelopeCodec(profile: .axoloty1CBOR, maximumPayloadBytes: 4_096)
        #expect(await runtime.publish(.channel(identifier: "c", payload: try codec.encode(text, as: .channel))) == .accepted)
        try await waitUntil("the send is blocked") { await transport.waitingForPublication() }

        let new = try thing(String(repeating: "n", count: 2_000))
        #expect(await runtime.replace(objectID: objectID, object: new, leaseMS: leaseMS) == .rejected(.capacityExceeded))
        let waiting = Task {
            await runtime.replace(objectID: objectID, object: new, leaseMS: leaseMS, waitingAtMost: .seconds(20))
        }
        try await waitUntil("the replacement waits") { await runtime.executor.publicationWaiters.count == 1 }
        await transport.releasePublication()
        #expect(await waiting.value == .accepted)
        try await waitUntil("the replacement is sent") { await transport.publications().count == 6 }
        // Only a leased object keeps its bytes.
        try await waitUntil("the budget is free again") {
            await runtime.executor.outboundBudget?.snapshot.frames == (leaseMS == nil ? 0 : 1)
        }
        await runtime.close()
    }
}
