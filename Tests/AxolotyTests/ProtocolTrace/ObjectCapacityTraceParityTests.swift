// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
import AxolotyProtocol
import AxolotyStaticRuntime
import AxolotyTestSupport
import AxolotyWire
import AxolotyStackTestSupport
import Testing
@_spi(AxolotyExperimental) @testable import Axoloty

/// A runtime tracks a fixed number of objects, its own and those of its peers
/// together. These cases state what happens above that limit (ADR 0021). A host
/// runtime takes 256 objects by default.
extension ProtocolTraceTests {
    enum ObjectCapacityCase: CaseIterable {
        case coaty3, axoloty1, axoloty1WithPresence

        var profile: WireProfile { self == .coaty3 ? .coaty3JSON : .axoloty1CBOR }
        var hasPresence: Bool { self == .axoloty1WithPresence }
    }

    @Test("A full table delivers peers untracked and gives slots to own objects", LargeStack(), arguments: ObjectCapacityCase.allCases)
    func fullObjectTable(_ kind: ObjectCapacityCase) async throws {
        try await checkFullTable(ObjectCapacityPair<1>.self, kind)
        try await checkFullTable(ObjectCapacityPair<16>.self, kind)
        try await checkFullTable(ObjectCapacityPair<64>.self, kind)
    }

    private func checkFullTable<let capacity: Int>(
        _: ObjectCapacityPair<capacity>.Type, _ kind: ObjectCapacityCase
    ) async throws {
        var pair = try await ObjectCapacityPair<capacity>(kind)
        for index in 1...(capacity + 5) {
            #expect(try await pair.receive(peer: 1, object: index) == .accepted)
            #expect(pair.lastActionCount == 1)
        }
        #expect(await pair.host.diagnosticsSnapshot().activeObjects == capacity)
        #expect(await pair.host.peerTrackingSnapshot()?.objects.count == capacity)
        // An untracked object is new each time. A tracked one is not.
        #expect(try await pair.receive(peer: 1, object: capacity + 5) == .accepted)
        #expect(pair.lastActionCount == 1)
        #expect(try await pair.receive(peer: 1, object: 1) == (kind == .axoloty1 ? .rejected(.duplicate) : .accepted))
        #expect(pair.lastActionCount == (kind == .coaty3 ? 1 : 0))

        // The first own object takes the slot of peer object 1.
        #expect(try await pair.advertiseOwn(1) == .accepted)
        #expect(try await pair.receive(peer: 1, object: 1) == .accepted)
        #expect(pair.lastActionCount == 1)
        #expect(await pair.host.diagnosticsSnapshot().activeObjects == capacity)
        // Its next Advertise after a withdrawal is tracked again.
        try await pair.withdrawOwn(1)
        #expect(await pair.host.diagnosticsSnapshot().activeObjects == capacity - 1)
        #expect(try await pair.receive(peer: 1, object: 1) == .accepted)
        #expect(pair.lastActionCount == 1)
        #expect(await pair.host.diagnosticsSnapshot().activeObjects == capacity)

        for index in 1...capacity { #expect(try await pair.advertiseOwn(index) == .accepted) }
        #expect(try await pair.advertiseOwn(capacity + 1) == .rejected(.capacityExceeded))
        // A repeat cannot announce an object again. Presence refreshes it instead.
        #expect(try await pair.advertiseOwn(1) == (kind.hasPresence ? .accepted : .rejected(.duplicate)))
        #expect(try await pair.receive(peer: 1, object: 1) == .accepted)
        #expect(pair.lastActionCount == 1)
        // The peer's withdrawal is delivered for an untracked object too.
        #expect(try await pair.withdraw(peer: 1, objects: 1...1) == .accepted)
        #expect(pair.lastActionCount == 1)
        try await pair.withdrawOwn(1)
        #expect(try await pair.advertiseOwn(capacity + 1) == .accepted)
        await pair.host.close()
    }

    /// With one slot, each step changes which object the table holds.
    @Test("Each peer Advertise says if the runtime tracks its object", arguments: ObjectCapacityCase.allCases)
    func trackingIsReported(_ kind: ObjectCapacityCase) async throws {
        let source = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000000100"))
        let peer = try capacityObjectID(owner: 1, index: 0)
        let capacities = try RuntimeCapacities(protocolMaximumObjects: 1)
        var builder = try kind.hasPresence
            ? RuntimeBuilder(
                sourceID: source, namespace: "capacity", capacities: capacities, presence: RuntimePresenceConfiguration()
            )
            : RuntimeBuilder(sourceID: source, namespace: "capacity", capacities: capacities)
        let stream = try builder.events(matchingAny: [.family(.advertise), .family(.deadvertise)], buffering: .fail(capacity: 32))
        let host = AxolotyRuntime(
            definition: try builder.finish(), transport: TestTransport(wireProfile: kind.profile),
            presence: RuntimePresenceEnvironment(clock: ParityClock().clock)
        )
        try await host.start()
        var events = stream.makeAsyncIterator()

        func receive(_ capability: ProtocolCapability, _ payload: [UInt8]) async throws {
            let route = try CoatyRoute.route(
                for: ProtocolRoutingKey(capability: capability, sourceID: peer), namespace: "capacity",
                eventTypeFilter: capability == .advertise ? Array("CoatyObject".utf8) : nil, profile: kind.profile
            )
            #expect(await host.receive(.profile(route: route, payload: payload, nowMS: 0)) == .accepted)
        }
        func advertise(_ index: Int) async throws {
            try await receive(.advertise, RuntimeWirePayload.advertiseEnvelope(
                object: capacityObject(capacityObjectID(owner: 1, index: index), profile: kind.profile),
                leaseMS: kind.hasPresence ? 45_000 : nil, ownerEpoch: kind.hasPresence ? 1 : nil, profile: kind.profile
            ))
        }

        try await advertise(1)
        #expect(await events.next()?.context.isTracked == true)
        try await advertise(2)
        #expect(await events.next()?.context.isTracked == false)

        let before = try #require(await host.peerTrackingSnapshot())
        let first = try capacityObjectID(owner: 1, index: 1)
        #expect(before.objects == [RuntimeTrackedPeerObject(sourceID: peer, objectID: first, hasPresenceLease: kind.hasPresence)])

        // The runtime's own object takes the slot of peer object 1.
        let ownID = try capacityObjectID(owner: 0, index: 1)
        let own = try capacityObject(ownID, profile: kind.profile)
        if kind.hasPresence {
            #expect(await host.advertise(objectID: ownID, object: own, leaseMS: 45_000) == .accepted)
        } else {
            let payload = try RuntimeWirePayload.advertiseEnvelope(object: own, profile: kind.profile)
            #expect(await host.publish(.advertise(payload), nowMS: 0) == .accepted)
        }
        let local = try #require(await events.next())
        #expect(local.context.provenance == .local)
        #expect(local.context.isTracked == nil)
        #expect(await host.peerTrackingSnapshot()?.objects.isEmpty == true)
        #expect(before.objects.first?.objectID == first)
        try await advertise(1)
        #expect(await events.next()?.context.isTracked == false)

        if kind.hasPresence {
            for _ in 0..<2 {
                try await advertise(2)
                #expect(await events.next()?.context.isTracked == false)
            }
        }

        // The slot is free again. The withdrawal itself has no value.
        let withdrawal = try RuntimeWirePayload.deadvertise(uuid: ownID, profile: kind.profile)
        #expect(await host.publish(.deadvertise(withdrawal), nowMS: 0) == .accepted)
        let withdrawn = try #require(await events.next())
        #expect(withdrawn.family == .deadvertise)
        #expect(withdrawn.context.isTracked == nil)
        try await advertise(2)
        #expect(await events.next()?.context.isTracked == true)

        // A reconnect keeps peer object 2 only if it has a lease. Without one,
        // the next Advertise takes the slot.
        await host.reconnect()
        let after = try #require(await host.peerTrackingSnapshot())
        #expect(after.transportEpoch != before.transportEpoch)
        let second = try capacityObjectID(owner: 1, index: 2)
        #expect(after.objects.map(\.objectID) == (kind.hasPresence ? [second] : []))
        try await advertise(1)
        #expect(await events.next()?.context.isTracked == !kind.hasPresence)
        await host.close()
    }

    /// Replacing a peer neither creates nor releases associations.
    @Test("An association outlives the slot of its peer on both profiles", arguments: ObjectCapacityCase.allCases)
    func replacedPeerKeepsAssociation(_ kind: ObjectCapacityCase) async throws {
        var pair = try await ObjectCapacityPair<16>(kind)
        #expect(try await pair.receive(peer: 1, object: 1, coreType: "IoSource") == .accepted)
        #expect(try await pair.advertiseOwn(1, coreType: "IoActor") == .accepted)
        #expect(try await pair.associate(peer: 1, source: 1, ownActor: 1) == .accepted)
        #expect(pair.associationCount == 1)
        for index in 2...16 { #expect(try await pair.advertiseOwn(index) == .accepted) }
        #expect(pair.associationCount == 1)
        #expect(try await pair.withdraw(peer: 1, objects: 1...1) == .accepted)
        #expect(pair.associationCount == 1)
        try await pair.withdrawOwn(1)
        #expect(pair.associationCount == 0)
        await pair.host.close()
    }

    @Test("The snapshot shows a full table, and nothing is refused")
    func fullTableIsVisible() async throws {
        var pair = try await ObjectCapacityPair<16>(.axoloty1)
        for index in 1...20 { _ = try await pair.receive(peer: 1, object: index) }
        let snapshot = await pair.host.diagnosticsSnapshot()
        #expect(snapshot.activeObjects == snapshot.capabilities.maximumObjects)
        await pair.host.close()
        for await diagnostic in await pair.host.diagnostics() { #expect(diagnostic.kind != .capacityExceeded) }
    }

    /// A host runtime takes four times the objects of the largest static preset.
    /// The other leg is the shared processor of the same size, because a static
    /// runtime of 256 slots needs more than a megabyte of stack.
    @Test("A default host runtime tracks 256 objects as the shared processor does", arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func defaultObjectCapacity(_ profile: WireProfile) async throws {
        let source = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000000100"))
        let host = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: source, namespace: "capacity").finish(),
            transport: TestTransport(wireProfile: profile)
        )
        try await host.start()
        #expect(await host.diagnosticsSnapshot().capabilities.maximumObjects == 256)
        let shared = SharedProcessorLeg(profile: profile)
        for index in 1...260 {
            let payload = try RuntimeWirePayload.advertiseEnvelope(
                object: capacityObject(capacityObjectID(owner: 1, index: index), profile: profile), profile: profile
            )
            let route = try CoatyRoute.route(
                for: ProtocolRoutingKey(capability: .advertise, sourceID: capacityObjectID(owner: 1, index: 0)),
                namespace: "capacity", eventTypeFilter: Array("CoatyObject".utf8), profile: profile
            )
            let receipt = await host.receive(.profile(route: route, payload: payload, nowMS: 0))
            #expect(shared.receive(route: route, payload: payload) == receipt)
            #expect(receipt == .accepted)
        }
        #expect(await host.diagnosticsSnapshot().activeObjects == 256)
        let tracked = try #require(await host.peerTrackingSnapshot())
        #expect(tracked.objects.count == 256)
        #expect(tracked.objects.allSatisfy { !$0.hasPresenceLease })
        #expect(Set(tracked.objects.map(\.objectID)) == Set(shared.objectIDs()))
        #expect(await host.conformanceObservation().state.activeObjectIDs == shared.objectIDs())

        // The peer leaves with one frame for each eight objects.
        for first in stride(from: 1, to: 256, by: 8) {
            let ids = try (first...(first + 7)).map { try capacityObjectID(owner: 1, index: $0) }
            let payload = try RuntimeWirePayload.deadvertise(
                uuid: ids[0], additionalIDs: Array(ids.dropFirst()), capacity: 1_024, profile: profile
            )
            let route = try CoatyRoute.route(
                for: ProtocolRoutingKey(capability: .deadvertise, sourceID: capacityObjectID(owner: 1, index: 0)),
                namespace: "capacity", eventTypeFilter: nil, profile: profile
            )
            #expect(await host.receive(.profile(route: route, payload: payload, nowMS: 0)) == .accepted)
            #expect(shared.receive(route: route, payload: payload) == .accepted)
        }
        #expect(await host.diagnosticsSnapshot().activeObjects == 0)
        #expect(await host.conformanceObservation().state.generation == shared.generation)
        await host.close()
    }

    /// A hosted runtime keeps the bytes of each leased object in its send pool.
    @Test func leasedObjectsLeaveRoomInTheHostedSendPool() async throws {
        let transport = TestTransport(wireProfile: .axoloty1CBOR)
        let source = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000000100"))
        let host = AxolotyRuntime(
            definition: try RuntimeBuilder(
                sourceID: source, namespace: "capacity",
                identity: RuntimeIdentity(id: source, name: "large"),
                capacities: RuntimeCapacities(
                    hosted: try RuntimeHostedLimits(maximumPayloadBytes: 65_536), base: try RuntimeCapacities()
                ),
                presence: try RuntimePresenceConfiguration()
            ).finish(),
            transport: transport,
            presence: RuntimePresenceEnvironment(clock: ParityClock().clock)
        )
        try await host.start()
        for index in 1...255 {
            let id = try capacityObjectID(owner: 0, index: index)
            let object = try capacityObject(id, profile: .axoloty1CBOR)
            #expect(await host.advertise(objectID: id, object: object, leaseMS: 45_000) == .accepted)
            try await waitUntil("the announcement") { await transport.deliveredMessages().count == index + 1 }
        }
        let extra = try capacityObjectID(owner: 0, index: 256)
        #expect(await host.advertise(
            objectID: extra, object: try capacityObject(extra, profile: .axoloty1CBOR), leaseMS: 45_000
        ) == .rejected(.capacityExceeded))

        await transport.blockNextPublication()
        let empty = try RuntimeWirePayload.emptyObject(profile: .axoloty1CBOR)
        for _ in 1...64 {
            #expect(await host.publish(.channel(identifier: "one", payload: empty)) == .accepted)
        }
        #expect(await host.publish(.channel(identifier: "two", payload: empty)) == .rejected(.capacityExceeded))
        #expect(await host.diagnosticsSnapshot().outboundRetention?.countRejections == 0)
        try await waitUntil("the blocked publication") { await transport.waitingForPublication() }
        await transport.releasePublication()
        try await waitUntil("the 64 messages") { await transport.deliveredMessages().count == 256 + 64 }
        await host.close()
        // Each object and the identity are withdrawn.
        #expect(await transport.deliveredMessages().count == 256 + 64 + 256)
    }
}

/// One shared processor on the heap, without a runtime around it.
private final class SharedProcessorLeg {
    private var processor: ProtocolProcessor<256>
    private var sink = InlineProtocolActionSink<4>()

    init(profile: WireProfile) { processor = ProtocolProcessor(wireCodec: WireCodec(profile: profile)) }

    var generation: UInt32 { processor.state.generation }

    func receive(route: String, payload: [UInt8]) -> RuntimeReceipt {
        let outcome = Array(route.utf8).withUnsafeBufferPointer { topic in
            payload.withUnsafeBufferPointer { bytes in
                guard let frame = try? BorrowedProtocolFrame(
                    topic: TopicView(topicBytes: topic.baseAddress!, length: topic.count),
                    payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
                ) else { return ProtocolProcessOutcome.rejected(.malformedFrame) }
                return processor.processInbound(.profile(frame), nowMS: 0, sink: &sink)
            }
        }
        sink.removeAll()
        return switch outcome {
        case .accepted: .accepted
        case .ignored: .ignored
        case .rejected(.capacityExceeded): .rejected(.capacityExceeded)
        case .rejected(let code): .rejected(.protocol(code))
        }
    }

    func objectIDs() -> [UUID16] {
        var state = ProtocolFixedStateSnapshot<256>()
        processor.copyState(into: &state)
        return (0..<state.activeObjectCount).compactMap { state.activeObjectIDs[$0] }
    }
}

/// A host runtime and a static runtime that get the same bytes. Each step
/// compares their outcome, actions, object identities and generation.
private struct ObjectCapacityPair<let capacity: Int>: ~Copyable {
    let kind: ProtocolTraceTests.ObjectCapacityCase
    let host: AxolotyRuntime
    let transport: TestTransport
    fileprivate var runtime: StaticRuntime<capacity, 512>
    private let source: UUID16
    let clock: PresenceTestClock
    var now: UInt32 = 0
    /// The number of actions of the last step, the same on both legs.
    private(set) var lastActionCount = 0
    private(set) var associationCount = 0

    init(_ kind: ProtocolTraceTests.ObjectCapacityCase, limit: Int = capacity) async throws {
        let source = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000000100"))
        let transport = TestTransport(wireProfile: kind.profile)
        let clock = PresenceTestClock()
        let capacities = try RuntimeCapacities(protocolMaximumObjects: limit)
        let host = AxolotyRuntime(
            definition: try (kind.hasPresence
                ? RuntimeBuilder(
                    sourceID: source, namespace: "capacity", capacities: capacities,
                    presence: RuntimePresenceConfiguration()
                )
                : RuntimeBuilder(sourceID: source, namespace: "capacity", capacities: capacities)).finish(),
            transport: transport,
            presence: RuntimePresenceEnvironment(clock: clock.clock)
        )
        let definition = try StaticRuntimeDefinition<512>(
            registryID: ObjectID(uuid: source), maximumObjects: limit,
            wireCodec: WireCodec(profile: kind.profile),
            presencePolicy: kind.hasPresence ? .enabled : .disabled
        )
        try await host.start()

        // Nothing may throw from here on: a noncopyable value cannot be
        // destroyed while it is only partly initialized.
        self.clock = clock
        self.kind = kind
        self.source = source
        self.transport = transport
        self.host = host
        runtime = StaticRuntime(
            definition: definition, routeClassifier: ExactProtocolRouteClassifier(externalRoute: "")
        )
    }

    mutating func receive(
        peer: Int, object index: Int, coreType: StaticString = "CoatyObject",
        owner: Int? = nil, epoch: Int? = 1
    ) async throws -> ProtocolProcessOutcome {
        let object = try capacityObject(
            capacityObjectID(owner: owner ?? peer, index: index), coreType: coreType, profile: kind.profile
        )
        let payload = try RuntimeWirePayload.advertiseEnvelope(
            object: object, leaseMS: kind.hasPresence && epoch != nil ? 45_000 : nil, ownerEpoch: kind.hasPresence ? epoch : nil,
            profile: kind.profile
        )
        return try await receive(.advertise, from: peer, payload: payload)
    }

    mutating func withdraw(peer: Int, objects: ClosedRange<Int>) async throws -> ProtocolProcessOutcome {
        let ids = try objects.map { try capacityObjectID(owner: peer, index: $0) }
        return try await receive(.deadvertise, from: peer, payload: RuntimeWirePayload.deadvertise(
            uuid: ids[0], additionalIDs: Array(ids.dropFirst()), capacity: 1_024, profile: kind.profile
        ))
    }

    mutating func associate(peer: Int, source: Int, ownActor: Int) async throws -> ProtocolProcessOutcome {
        var output = [UInt8](repeating: 0, count: 256)
        let sourceID = try capacityObjectID(owner: peer, index: source)
        let actorID = try capacityObjectID(owner: 0, index: ownActor)
        let route = try CoatyRoute.route(
            for: ProtocolRoutingKey(capability: .ioValue, sourceID: sourceID),
            namespace: "capacity", eventTypeFilter: nil, profile: kind.profile
        )
        let length = try output.withUnsafeMutableBufferPointer { buffer throws(WireEncodeError) -> Int in
            var writer = WireCodec(profile: kind.profile).writer(buffer: buffer.baseAddress!, capacity: buffer.count)
            try writer.beginObject()
            try writer.writeUUIDField("ioActorId", actorID)
            try writer.writeComma()
            try writer.writeUUIDField("ioSourceId", sourceID)
            try writer.writeComma()
            try writeField("associatingRoute", route, to: &writer)
            try writer.endObject()
            return writer.position
        }
        return try await receive(.associate, from: peer, payload: Array(output.prefix(length)))
    }

    /// Advertises on both legs. The static leg sends the bytes of the host,
    /// because only the host knows its owner epoch.
    mutating func advertiseOwn(
        _ index: Int, coreType: StaticString = "CoatyObject"
    ) async throws -> ProtocolProcessOutcome {
        let transport = transport
        let id = try capacityObjectID(owner: 0, index: index)
        let object = try capacityObject(id, coreType: coreType, profile: kind.profile)
        let written = await transport.deliveredMessages().count
        let receipt: RuntimeReceipt
        var payload = try RuntimeWirePayload.advertiseEnvelope(object: object, profile: kind.profile)
        if kind.hasPresence {
            receipt = await host.advertise(objectID: id, object: object, leaseMS: 45_000)
            payload = try RuntimeWirePayload.advertiseEnvelope(
                object: object, leaseMS: 45_000, ownerEpoch: 1, profile: kind.profile
            )
        } else {
            receipt = await host.publish(.advertise(payload), nowMS: now)
        }
        let observed = await host.conformanceObservation()
        if case .publish(let publication) = observed.actions.first {
            payload = publication.payload
            try await waitUntil("the publication") { await transport.deliveredMessages().count == written + 1 }
        } else if receipt == .accepted {
            // The host answers a repeated lease from its own declaration.
            return .accepted
        }
        let outcome = send(.advertise, payload: payload)
        try check(outcome, receipt, observed)
        return outcome
    }

    mutating func withdrawOwn(_ index: Int) async throws {
        let transport = transport
        let payload = try RuntimeWirePayload.deadvertise(
            uuid: capacityObjectID(owner: 0, index: index), profile: kind.profile
        )
        let written = await transport.deliveredMessages().count
        let receipt = await host.publish(.deadvertise(payload), nowMS: now)
        #expect(receipt == .accepted)
        try check(send(.deadvertise, payload: payload), receipt, await host.conformanceObservation())
        try await waitUntil("the withdrawal") { await transport.deliveredMessages().count == written + 1 }
    }

    fileprivate mutating func send(_ capability: ProtocolCapability, payload: [UInt8], correlation: UUID16? = nil) -> ProtocolProcessOutcome {
        payload.withUnsafeBufferPointer { bytes in
            guard let operation = try? ProtocolLocalOperation(
                capability: capability, sourceID: source, correlationID: correlation,
                payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
            ) else { return .rejected(.malformedPayload) }
            return runtime.send(operation, nowMS: now)
        }
    }

    fileprivate mutating func receive(
        _ capability: ProtocolCapability, from peer: Int, payload: [UInt8]
    ) async throws -> ProtocolProcessOutcome {
        let filter: String? = switch capability {
        case .advertise: "CoatyObject"
        case .associate: "context"
        default: nil
        }
        let route = try CoatyRoute.route(
            for: ProtocolRoutingKey(capability: capability, sourceID: capacityObjectID(owner: peer, index: 0)),
            namespace: "capacity",
            eventTypeFilter: filter.map { Array($0.utf8) },
            profile: kind.profile
        )
        let receipt = await host.receive(.profile(route: route, payload: payload, nowMS: now))
        let outcome = Array(route.utf8).withUnsafeBufferPointer { topic in
            payload.withUnsafeBufferPointer { bytes in
                runtime.receive(
                    topic: ByteSlice(bytes: topic.baseAddress!, length: topic.count),
                    payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count),
                    nowMS: now
                )
            }
        }
        try check(outcome, receipt, await host.conformanceObservation())
        return outcome
    }

    fileprivate mutating func check(
        _ outcome: ProtocolProcessOutcome, _ receipt: RuntimeReceipt, _ observed: RuntimeConformanceObservation
    ) throws {
        let expected: RuntimeReceipt = switch outcome {
        case .accepted: .accepted
        case .ignored: .ignored
        case .rejected(.capacityExceeded): .rejected(.capacityExceeded)
        case .rejected(let code): .rejected(.protocol(code))
        }
        try #require(receipt == expected)
        var actions: [OwnedProtocolAction] = []
        runtime.drain { actions.append($0.owned()) }
        try #require(actions == observed.actions)
        if case .rejected = outcome { #expect(actions.isEmpty) }
        var state = ProtocolFixedStateSnapshot<capacity>()
        runtime.copyState(into: &state)
        let ids = (0..<state.activeObjectCount).compactMap { state.activeObjectIDs[$0] }
        try #require(observed.state.activeObjectIDs == ids)
        try #require(observed.state.generation == runtime.state.generation)
        try #require(observed.state.associationSourceIDs == (0..<state.associationCount).compactMap {
            state.associationSourceIDs[$0]
        })
        lastActionCount = actions.count
        associationCount = state.associationCount
    }
}

private func capacityObjectID(owner: Int, index: Int) throws -> UUID16 {
    let digits = String(1_000_000 * (owner + 1) + index)
    let suffix = String(repeating: "0", count: 12 - digits.count) + digits
    return try #require(UUID16(parsing: "11111111-1111-4111-8111-\(suffix)"))
}

private func writeField(
    _ key: StaticString, _ value: String, to writer: inout WireWriter
) throws(WireEncodeError) {
    var bytes = Array(value.utf8)
    let length = bytes.count
    try bytes.withUnsafeMutableBufferPointer { buffer throws(WireEncodeError) in
        try writer.writeStringField(key, ByteSlice(bytes: UnsafePointer(buffer.baseAddress!), length: length))
    }
}

private func capacityObject(
    _ id: UUID16, coreType: StaticString = "CoatyObject", profile: WireProfile
) throws -> [UInt8] {
    var output = [UInt8](repeating: 0, count: 256)
    let length = try output.withUnsafeMutableBufferPointer { buffer throws(WireEncodeError) -> Int in
        var writer = WireCodec(profile: profile).writer(buffer: buffer.baseAddress!, capacity: buffer.count)
        try writer.beginObject()
        try writer.writeUUIDField("objectId", id)
        try writer.writeComma()
        try writeField("coreType", "\(coreType)", to: &writer)
        try writer.writeComma()
        try writeField("objectType", "coaty.\(coreType)", to: &writer)
        try writer.endObject()
        return writer.position
    }
    return Array(output.prefix(length))
}

// S2–S7. The pair checks host and static actions, generations, objects
// and associations at every send and receive.
extension ProtocolTraceTests {
    @Test("S2 local saturation delivers twice before admitting the same key")
    func trackingSaturation() async throws {
        var pair = try await ObjectCapacityPair<2>(.axoloty1WithPresence, limit: 1)
        #expect(try await pair.advertiseOwn(1) == .accepted)
        #expect(try await pair.advertiseOwn(2) == .rejected(.capacityExceeded))
        for _ in 0..<2 {
            #expect(try await pair.receive(peer: 1, object: 1) == .accepted)
            #expect(pair.lastActionCount == 1)
            #expect(await pair.host.peerTrackingSnapshot()?.objects.isEmpty == true)
        }
        try await pair.withdrawOwn(1)
        #expect(try await pair.receive(peer: 1, object: 1) == .accepted)
        #expect(pair.lastActionCount == 1)
        #expect(await pair.host.peerTrackingSnapshot()?.objects.count == 1)
        #expect(try await pair.receive(peer: 1, object: 1) == .accepted)
        #expect(pair.lastActionCount == 0)
        await pair.host.close()
    }

    @Test("S3 prefer unleased, then oldest, then first slot", arguments: [false, true])
    func trackingVictims(tied: Bool) async throws {
        var pair = try await ObjectCapacityPair<3>(.axoloty1WithPresence)
        for index in 1...2 { #expect(try await pair.receive(peer: 1, object: index) == .accepted) }
        pair.advance(10)
        if !tied { #expect(try await pair.receive(peer: 1, object: 1) == .accepted) }
        #expect(try await pair.receive(peer: 1, object: 3, epoch: nil) == .accepted)
        let initial = try #require(await pair.host.peerTrackingSnapshot())
        #expect(initial.objects.filter { !$0.hasPresenceLease }.count == 1)
        for _ in 0..<2 {
            #expect(try await pair.advertiseOwn(1) == .accepted)
            let rows = try #require(await pair.host.peerTrackingSnapshot()).objects
            let leased = initial.objects.filter(\.hasPresenceLease)
            #expect(rows.count == 2)
            #expect(leased.count == 2)
            #expect(rows.allSatisfy { leased.contains($0) })
        }
        #expect(try await pair.advertiseOwn(2) == .accepted)
        let survivor = try capacityObjectID(owner: 1, index: tied ? 2 : 1)
        #expect(await pair.host.peerTrackingSnapshot()?.objects.map(\.objectID) == [survivor])
        await pair.host.close()
    }

    @Test("S4 silent lease renewal changes expiry even without a generation change")
    func trackingRenewal() async throws {
        var pair = try await ObjectCapacityPair<2>(.axoloty1WithPresence, limit: 1)
        #expect(try await pair.receive(peer: 1, object: 1) == .accepted)
        let generation = pair.runtime.state.generation
        pair.advance(10_000)
        #expect(try await pair.receive(peer: 1, object: 1) == .accepted)
        #expect(pair.runtime.state.generation == generation)
        #expect(pair.lastActionCount == 0)
        for time: UInt32 in [45_000, 54_999, 55_000] {
            try await pair.sweep(time, expired: time == 55_000)
        }
        await pair.host.close()
    }

    @Test("S5 interrupt once, resume once or reset", arguments: [false, true])
    func trackingInterruption(reset: Bool) async throws {
        var pair = try await ObjectCapacityPair<4>(.axoloty1WithPresence)
        try await pair.connectEndpoints()
        #expect(try await pair.receive(peer: 2, object: 2, epoch: nil) == .accepted)
        let id = try capacityObjectID(owner: 0, index: 42)
        let receipt = await pair.host.request(.discover(correlationID: id, payload: [0xa0], timeoutMS: nil))
        let outcome = pair.send(.discover, payload: [0xa0], correlation: id)
        try pair.check(outcome, receipt, await pair.host.conformanceObservation())
        let before = pair.runtime.state
        #expect(before.activeAssociations == 1)
        #expect(before.pendingCorrelations == 1)
        if reset {
            pair.runtime.resetTransport()
            await pair.host.stop()
            #expect(await pair.host.peerTrackingSnapshot() == nil)
        } else {
            pair.runtime.suspendPresence()
            pair.runtime.suspendPresence()
            pair.advance(1_000)
            await pair.host.reconnect()
            let rows = try #require(await pair.host.peerTrackingSnapshot()).objects
            #expect(rows.count == 1)
            #expect(rows.first?.hasPresenceLease == true)
            #expect(await pair.host.diagnosticsSnapshot().pendingRequests == 0)
            pair.runtime.resumePresence(nowMS: 1_000)
            pair.runtime.resumePresence(nowMS: 2_000)
        }
        let after = pair.runtime.state
        #expect(after.generation == before.generation &+ 1)
        #expect(after.activeAssociations == 0)
        #expect(after.pendingCorrelations == 0)
        #expect(after.activeObjects == (reset ? 1 : 2))
        if !reset {
            try await pair.sweep(45_999, expired: false)
            try await pair.sweep(46_000, expired: true)
        }
        await pair.host.close()
    }

    @Test("S6 association survives absence and first return", arguments: [false, true], [false, true])
    func trackingAssociation(displace: Bool, withdraw: Bool) async throws {
        var pair = try await ObjectCapacityPair<4>(.axoloty1WithPresence, limit: 2)
        try await pair.connectEndpoints()
        if displace {
            #expect(try await pair.advertiseOwn(2) == .accepted)
            try await pair.withdrawOwn(2)
        } else {
            try await pair.sweep(45_000, expired: true)
        }
        #expect(pair.runtime.state.activeAssociations == 1)
        #expect(try await pair.receive(peer: 1, object: 1, coreType: "IoSource", epoch: 2) == .accepted)
        #expect(pair.associationCount == 1)
        if withdraw {
            #expect(try await pair.withdraw(peer: 1, objects: 1...1) == .accepted)
        } else {
            #expect(try await pair.receive(peer: 1, object: 1, coreType: "IoSource", epoch: 3) == .accepted)
        }
        #expect(pair.associationCount == 0)
        await pair.host.close()
    }

    @Test("S7 one mixed withdrawal only ends the sending peer's keys")
    func trackingSharedEndpoint() async throws {
        var pair = try await ObjectCapacityPair<4>(.axoloty1WithPresence)
        try await pair.connectEndpoints()
        #expect(try await pair.receive(peer: 2, object: 1, coreType: "IoSource", owner: 1) == .accepted)
        #expect(try await pair.receive(peer: 1, object: 2) == .accepted)
        let shared = try capacityObjectID(owner: 1, index: 1)
        let other = try capacityObjectID(owner: 1, index: 2)
        let ids = [CoatyRoute.uuidString(shared), CoatyRoute.uuidString(shared), "opaque", CoatyRoute.uuidString(other)]
        let payload = ResponderValue.object([("objectIds", .array(ids.map(ResponderValue.text)))]).bytes(.axoloty1CBOR)
        #expect(try await pair.receive(.deadvertise, from: 1, payload: payload) == .accepted)
        #expect(pair.lastActionCount == 1)
        #expect(pair.associationCount == 1)
        let rows = try #require(await pair.host.peerTrackingSnapshot()).objects
        let survivor = try capacityObjectID(owner: 2, index: 0)
        #expect(rows == [RuntimeTrackedPeerObject(sourceID: survivor, objectID: shared, hasPresenceLease: true)])
        await pair.host.close()
    }
}

private extension ObjectCapacityPair {
    mutating func advance(_ time: UInt32) {
        now = time
        clock.advance(to: UInt64(time))
    }

    mutating func sweep(_ time: UInt32, expired: Bool) async throws {
        now = time
        try await clock.tick(at: UInt64(time))
        let removed = runtime.expirePresence(nowMS: time)
        #expect((removed != nil) == expired)
        let observed = await host.conformanceObservation()
        #expect(observed.state.activeObjectIDs.count == runtime.state.activeObjects)
        #expect(observed.state.associationSourceIDs.count == runtime.state.activeAssociations)
        #expect(await host.peerTrackingSnapshot()?.objects.isEmpty == expired)
    }

    mutating func connectEndpoints() async throws {
        #expect(try await receive(peer: 1, object: 1, coreType: "IoSource") == .accepted)
        #expect(try await advertiseOwn(1, coreType: "IoActor") == .accepted)
        #expect(try await associate(peer: 1, source: 1, ownActor: 1) == .accepted)
        #expect(associationCount == 1)
    }
}
