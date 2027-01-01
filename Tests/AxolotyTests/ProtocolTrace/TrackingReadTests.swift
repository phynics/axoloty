// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire
import Testing
@_spi(AxolotyExperimental) @testable import Axoloty

extension ProtocolTraceTests {
    @Test("Tracking pressure and G8 with a bounded read", .timeLimit(.minutes(1)))
    func trackingReadTrial() async throws {
        try await TrackingTrial(name: "snapshot", flag: nil) { executor, target in
            guard let snapshot = executor.peerTrackingSnapshot() else {
                Issue.record("running read was unavailable")
                return .init(full: false, hasTarget: nil, bytes: 0)
            }
            let tracked = snapshot.objects.contains {
                $0.sourceID == target && $0.objectID == trialObject && $0.hasPresenceLease
            }
            return .init(
                full: false, hasTarget: tracked, bytes: snapshot.objects.count * MemoryLayout<RuntimeTrackedPeerObject>.stride
            )
        }.compare()
    }
}

extension ProtocolTraceTests {
    @Test("G1 to G3 absence between two non-full samples, and silent return", arguments: [false, true], [false, true])
    func trackingTransient(healthy: Bool, freeSlot: Bool) async throws {
        let clock = PresenceTestClock()
        let limits = try RuntimeCapacities(protocolMaximumObjects: 2)
        var builder = try presenceBuilder(capacities: limits)
        let stream = try builder.events(matching: .family(.advertise), buffering: .fail(capacity: 8))
        let host = AxolotyRuntime(
            definition: try builder.finish(), transport: TestTransport(wireProfile: .axoloty1CBOR),
            presence: RuntimePresenceEnvironment(clock: clock.clock)
        )
        try await host.start()
        let source = try #require(UUID16(parsing: "11111111-1111-4111-8111-100000000000"))
        let peer = try #require(UUID16(parsing: "11111111-1111-4111-8111-100000000001"))
        let local = try #require(UUID16(parsing: "22222222-1111-4111-8111-100000000000"))
        let target = try presenceAdvertiseFrame(source, leaseMS: 45_000)
        #expect(await host.receive(target) == .accepted)
        let initial = try #require(await host.peerTrackingSnapshot())
        if healthy {
            for time: UInt64 in [10_000, 20_000, 30_000, 40_000] {
                try await clock.tick(at: time)
                #expect(await host.receive(target) == .accepted)
                #expect(await host.peerTrackingSnapshot()?.objects == initial.objects)
            }
        }
        let instant: UInt64 = healthy ? 44_000 : 30_000
        try await clock.tick(at: instant)
        #expect(await host.diagnosticsSnapshot().activeObjects == 1)
        #expect(await host.receive(try presenceAdvertiseFrame(peer, leaseMS: 45_000)) == .accepted)
        let object = try presenceObject(local)
        #expect(await host.advertise(objectID: local, object: object, leaseMS: 45_000) == .accepted)
        if freeSlot {
            let withdrawal = try RuntimeWirePayload.deadvertise(uuid: local, profile: .axoloty1CBOR)
            #expect(await host.publish(.deadvertise(withdrawal)) == .accepted)
            #expect(await host.diagnosticsSnapshot().activeObjects == 1)
        }
        #expect(await host.peerTrackingSnapshot()?.objects.map(\.sourceID) == [peer])
        try await clock.tick(at: 50_000)
        if healthy {
            #expect(await host.receive(target) == .accepted)
            let rows = try #require(await host.peerTrackingSnapshot()).objects
            #expect(rows.contains { $0.sourceID == source } == freeSlot)
            if freeSlot {
                let withdrawal = try RuntimeWirePayload.deadvertise(uuid: peer, profile: .axoloty1CBOR)
                let route = try CoatyRoute.route(
                    for: ProtocolRoutingKey(capability: .deadvertise, sourceID: peer), namespace: "presence",
                    profile: .axoloty1CBOR
                )
                #expect(await host.receive(.profile(route: route, payload: withdrawal, nowMS: 50_000)) == .accepted)
                // Polling only at the endpoints conceals X's intervening displacement.
                #expect(await host.peerTrackingSnapshot()?.objects == initial.objects)
            }
        }
        try await clock.tick(at: 55_001)
        let expiries = await host.presenceExpiries()
        await host.close()
        var deliveries: [Bool?] = []
        for await event in stream where event.context.sourceID == source {
            deliveries.append(event.context.isTracked)
        }
        #expect(deliveries == (healthy ? [true, freeSlot] : [true]))
        var expired: [UUID16] = []
        for await expiry in expiries { expired.append(expiry.sourceID) }
        // The samples miss the displacement. The expiry does not.
        #expect(expired == (healthy ? [] : [source]))
    }
}
