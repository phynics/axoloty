// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire
import Testing
@testable import Axoloty

// The object ID deliberately differs from every source ID. X has no
// accompanying identity. All owners can use the same object ID.
let trialObject = UUID16(parsing: "99999999-1111-4111-8111-100000000000")!

private func trialAnnouncement(_ peer: UUID16) throws -> RuntimeInboundFrame {
    let route = try CoatyRoute.route(
        for: ProtocolRoutingKey(capability: .advertise, sourceID: peer), namespace: "presence",
        eventTypeFilter: Array("IoSource".utf8), profile: .axoloty1CBOR
    )
    let payload = try RuntimeWirePayload.advertiseEnvelope(
        object: presenceObject(trialObject), leaseMS: 45_000, ownerEpoch: 1, profile: .axoloty1CBOR
    )
    return .profile(route: route, payload: payload, nowMS: 7)
}

private struct TrialCatalogue {
    struct Key: Hashable {
        let source: UUID16
        let object: UUID16
    }

    private var objects: [Key: [UInt8]] = [:]
    private(set) var bytes = 0
    private(set) var edits = 0
    var count: Int { objects.count }

    mutating func apply(_ event: RuntimeEventValue, object: UUID16) throws {
        let key = Key(source: event.context.sourceID, object: object)
        let previous = objects[key]
        let retained = bytes - (previous?.count ?? 0) + event.value.count
        try #require(previous != nil || count < 512)
        try #require(event.value.count <= 2_048 && retained <= 16 * 1_024 * 1_024)
        if let previous, previous != event.value { edits += 1 }
        objects[key] = event.value
        bytes = retained
    }
}

// Each observation has its own test file so a historical build needs only the
// API it shipped. Trees up to 1.10.0 report no expiry at the end of a replay.
struct TrackingTrial {
    struct Sample: Equatable, Sendable {
        let full: Bool
        let hasTarget: Bool?
        let bytes: Int
    }

    let name: String
    let flag: (@Sendable (RuntimeEventContext) -> Bool?)?
    let read: (@Sendable (isolated ProtocolExecutor, UUID16) -> Sample)?

    private struct History: Equatable {
        var samples: [Sample] = []
        var flags: [Bool?] = []
        var deliveries: [UUID16] = []
        var decisionMS: UInt64?
    }

    func compare() async throws {
        for slots in [1, 2, 256] {
            let lost = try await replay(slots: slots, healthy: false)
            let live = try await replay(slots: slots, healthy: true)
            #expect(lost == live)
        }
    }

    // Shift time zero 25 ms past the timer origin. Its next two sweeps
    // around the lease boundary are then at 44,975 and 45,025.
    private func replay(slots: Int, healthy: Bool) async throws -> History {
        let clock = PresenceTestClock()
        var builder = try presenceBuilder(capacities: RuntimeCapacities(protocolMaximumObjects: slots))
        let stream = try builder.events(matching: .family(.advertise), buffering: .fail(capacity: 32))
        let host = AxolotyRuntime(
            definition: try builder.finish(), transport: TestTransport(wireProfile: .axoloty1CBOR),
            presence: RuntimePresenceEnvironment(clock: clock.clock)
        )
        try await host.start()
        let expiries = await host.presenceExpiries()
        var events = stream.makeAsyncIterator()
        let peers = try (0...slots).map { index in
            try #require(UUID16(parsing: "11111111-1111-4111-8111-\(100_000_000_000 + index)"))
        }
        let target = peers[0]
        let frames = try peers.map(trialAnnouncement)
        var catalogue = TrialCatalogue()
        var history = History()
        var longest = Duration.zero
        func observe(at time: UInt64) async {
            guard let read else { return }
            let (sample, duration) = await host.executor.timeTrackingRead(target, read)
            longest = max(longest, duration)
            history.samples.append(sample)
            // Two explicit controls. After observing absence, allow one
            // healthy interval. A full-table sample instead arms the
            // provider fallback once, at the time of that sample.
            if history.decisionMS == nil {
                if sample.hasTarget == false { history.decisionMS = time + 10_000 }
                if sample.hasTarget == nil && sample.full { history.decisionMS = time + 45_000 }
            }
        }
        func send(_ index: Int) async {
            #expect(await host.receive(frames[index]) == .accepted)
        }
        func delivered(_ expected: UUID16, tracked: Bool?) async throws {
            let event = try #require(await events.next())
            #expect(event.context.sourceID == expected)
            history.deliveries.append(event.context.sourceID)
            if expected != .zero {
                try catalogue.apply(event, object: trialObject)
            }
            if let flag {
                let value = flag(event.context)
                #expect(value == tracked)
                history.flags.append(value)
            }
        }

        clock.advance(to: 25)
        for (index, id) in peers.enumerated() {
            await send(index)
            try await delivered(id, tracked: index < slots)
            await observe(at: 0)
        }
        for time: UInt64 in [5_010, 15_010, 25_010, 35_010, 45_010] {
            if time == 45_010 {
                try await clock.tick(at: 25 + 44_975)
                #expect(clock.sleepingUntil == 25 + 45_025)
                await observe(at: 44_975)
            }
            try await clock.tick(at: 25 + time)
            // Y substitutes for X in the lost history. Keep the other rows
            // newer in both runs, with identical frame counts and lengths.
            if healthy || slots > 1 { await send(healthy ? 0 : 1) }
            clock.advance(to: 25 + time + 2)
            for index in 1..<slots { await send(index) }
            await observe(at: time + 2)
        }
        clock.advance(to: 25 + 45_015)
        let own = try #require(UUID16(parsing: "22222222-1111-4111-8111-100000000000"))
        let local = try presenceObject(own)
        #expect(await host.advertise(objectID: own, object: local, leaseMS: 45_000) == .accepted)
        try await delivered(.zero, tracked: nil)
        await observe(at: 45_015)
        for time: UInt64 in [45_025, 55_001] {
            try await clock.tick(at: 25 + time)
            await observe(at: time)
        }
        if let last = history.samples.last {
            if last.hasTarget != nil {
                #expect(history.samples.dropLast(3).allSatisfy { $0.hasTarget == true })
                #expect(history.samples.suffix(3).allSatisfy { $0.hasTarget == false })
            } else {
                #expect(last.full)
            }
        }
        let prefix = history
        #expect(catalogue.count == slots + 1)
        // A tracked flag does not arm a deadline. In both histories
        // the last flag for X was true, regardless of the 257th key.
        let expected: UInt64? = flag != nil ? nil : (prefix.samples.last?.hasTarget == nil ? 45_000 : 55_015)
        #expect(prefix.decisionMS == expected)
        let falseRemoval = healthy && (prefix.decisionMS ?? .max) <= 55_001
        #expect(falseRemoval == (healthy && expected == 45_000))
        try await clock.tick(at: 25 + 55_010)
        if healthy {
            await send(0)
            try await delivered(target, tracked: false)
            let withdrawal = try RuntimeWirePayload.deadvertise(uuid: own, profile: .axoloty1CBOR)
            #expect(await host.publish(.deadvertise(withdrawal)) == .accepted)
            await send(0)
            try await delivered(target, tracked: true)
        }
        #expect(catalogue.edits == 0)
        await host.close()
        while let event = await events.next() { Issue.record("unexpected delivery \(event.context.sourceID)") }
        // Every sampled observation above is the same in both histories. Only the
        // lease that the runtime keeps for X tells them apart (ADR 0028). The
        // peer without a slot is never refreshed, so its lease ends in both.
        var expired: [UUID16] = []
        for await expiry in expiries { expired.append(expiry.sourceID) }
        #expect(expired.count == (healthy ? 1 : 2))
        #expect(Set(expired) == (healthy ? [peers[slots]] : [target, peers[slots]]))
        print("tracking metrics \(name) slots=\(slots) healthy=\(healthy) reads=\(prefix.samples.count) "
            + "flags=\(prefix.flags.count) falseRemoval=\(falseRemoval) bytes=\(catalogue.bytes) "
            + "maxRead=\(longest) rowBytes=\(prefix.samples.map(\.bytes).max() ?? 0)")
        return prefix
    }
}

private extension ProtocolExecutor {
    func timeTrackingRead(
        _ target: UUID16, _ read: @Sendable (isolated ProtocolExecutor, UUID16) -> TrackingTrial.Sample
    ) -> (TrackingTrial.Sample, Duration) {
        let start = ContinuousClock.now
        let sample = read(self, target)
        return (sample, start.duration(to: .now))
    }
}

extension ProtocolTraceTests {
    @Test("Tracking pressure and G8 with the 1.8 table sample", .timeLimit(.minutes(1)))
    func trackingSampleTrial() async throws {
        try await TrackingTrial(name: "sample", flag: nil) { executor, _ in
            let diagnostics = executor.diagnosticsSnapshot()
            let full = diagnostics.activeObjects == diagnostics.capabilities.maximumObjects
            return .init(full: full, hasTarget: nil, bytes: MemoryLayout<Bool>.stride)
        }.compare()
    }
}

extension ProtocolTraceTests {
    @Test("Tracking pressure with an unread burst and a responding provider", .timeLimit(.minutes(1)))
    func trackingBurstTrial() async throws {
        let clock = PresenceTestClock()
        let transport = TestTransport(wireProfile: .axoloty1CBOR)
        var builder = try presenceBuilder()
        let replies = try builder.events(matching: .family(.resolve), buffering: .fail(capacity: 1))
        let host = AxolotyRuntime(
            definition: try builder.finish(), transport: transport,
            presence: RuntimePresenceEnvironment(clock: clock.clock)
        )
        try await host.start()
        await #expect(throws: RuntimeObservationError.overflowed(capacity: 32)) {
            try await host.observe(.family(.advertise), overflow: .lossSensitive(capacity: 32)) { _ in
                for index in 0...256 {
                    let id = try #require(UUID16(parsing: "11111111-1111-4111-8111-\(100_000_000_000 + index)"))
                    #expect(await host.receive(try trialAnnouncement(id)) == .accepted)
                }
            }
        }
        #expect(await host.diagnosticsSnapshot().activeObjects == 256)
        #expect(await host.state() == .running)

        // This responder has no Advertise. The catalogue horizon counts
        // from the validated answer, independently of the request cadence.
        let responder = try #require(UUID16(parsing: "33333333-1111-4111-8111-100000000000"))
        let object = try presenceObject(trialObject)
        let payload = try RuntimeWirePayload.advertiseEnvelope(object: object, profile: .axoloty1CBOR)
        var events = replies.makeAsyncIterator()
        var deadline: UInt64 = 0
        var slowest = Duration.zero
        for index in 0..<5 {
            let time = UInt64(index * 10_000)
            try await clock.tick(at: time)
            let id = try #require(UUID16(parsing: "44444444-1111-4111-8111-\(100_000_000_000 + index)"))
            let route = try CoatyRoute.route(
                for: ProtocolRoutingKey(capability: .resolve, sourceID: responder, correlationID: id),
                namespace: "presence", profile: .axoloty1CBOR
            )
            let start = ContinuousClock.now
            #expect(await host.request(.discover(correlationID: id, payload: [0xa0], timeoutMS: nil)) == .accepted)
            try await waitUntil("Discover submitted") { await transport.publications().count == index + 1 }
            if index < 4 {
                #expect(await host.receive(.profile(route: route, payload: payload, nowMS: UInt32(time))) == .accepted)
                let answer = try #require(await events.next())
                try #require(answer.context.sourceID == responder && answer.context.correlationID == id)
                try #require(answer.value == payload)
                slowest = max(slowest, start.duration(to: .now))
                deadline = time + 45_000
            }
            #expect(await host.cancel(correlationID: id))
        }
        #expect(deadline == 75_000)
        try await clock.tick(at: deadline)
        #expect(await host.diagnosticsSnapshot().activeObjects == 0)
        print("tracking answer metrics maxRoundTrip=\(slowest)")
        await host.close()
    }
}
