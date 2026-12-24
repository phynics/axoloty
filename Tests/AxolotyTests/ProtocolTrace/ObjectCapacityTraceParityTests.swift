// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
import AxolotyProtocol
import AxolotyStaticRuntime
import AxolotyTestSupport
import AxolotyWire
import Testing
@testable import Axoloty

/// A runtime tracks a fixed number of objects, its own and those of its peers
/// together. These cases state what happens above that limit. The pairs use 64
/// objects on both legs; a host runtime takes 256 by default.
extension ProtocolTraceTests {
    enum ObjectCapacityCase: CaseIterable {
        case coaty3, axoloty1, axoloty1WithPresence

        var profile: WireProfile { self == .coaty3 ? .coaty3JSON : .axoloty1CBOR }
        var hasPresence: Bool { self == .axoloty1WithPresence }
    }

    @Test("A participant cannot advertise more than 64 own objects", arguments: ObjectCapacityCase.allCases)
    func largeParticipant(_ kind: ObjectCapacityCase) async throws {
        var pair = try await ObjectCapacityPair<64>(kind)
        for index in 1...70 {
            let outcome = try await pair.advertiseOwn(index)
            #expect(outcome == (index <= 64 ? .accepted : .rejected(.capacityExceeded)))
        }
        #expect(await pair.transport.deliveredMessages().count == 64)
        // A repeat cannot announce an object again. Presence refreshes it instead.
        #expect(try await pair.advertiseOwn(1) == (kind.hasPresence ? .accepted : .rejected(.duplicate)))
        #expect(await pair.transport.deliveredMessages().count == 64)

        try await pair.withdrawOwn(1)
        #expect(try await pair.advertiseOwn(65) == .accepted)
        await pair.host.close()
    }

    @Test("An observer of 120 peer objects tracks 64", arguments: ObjectCapacityCase.allCases)
    func observerOfThree(_ kind: ObjectCapacityCase) async throws {
        var pair = try await ObjectCapacityPair<64>(kind)
        let outcomes = try await pair.receiveThreePeers()
        let refused = outcomes.filter { $0 == .rejected(.capacityExceeded) }.count
        #expect(outcomes.prefix(64).allSatisfy { $0 == .accepted })
        #expect(refused == (kind == .coaty3 ? 0 : 56))
        #expect(await pair.host.diagnosticsSnapshot().activeObjects == 64)
        // On `axoloty/1`, the peers also use up the slots for own objects.
        #expect(try await pair.advertiseOwn(1) == (kind == .coaty3 ? .accepted : .rejected(.capacityExceeded)))
        await pair.host.close()
    }

    @Test("A withdrawal frees slots, but a refused object returns only when it is sent again",
          arguments: ObjectCapacityCase.allCases)
    func recoveryAfterWithdrawal(_ kind: ObjectCapacityCase) async throws {
        var pair = try await ObjectCapacityPair<64>(kind)
        _ = try await pair.receiveThreePeers()
        // The first 24 objects of B are tracked. Nothing of C is.
        #expect(try await pair.withdraw(peer: 3, objects: 40...40) == .accepted)
        #expect(await pair.host.diagnosticsSnapshot().activeObjects == 64)
        // More identities in one frame exceed the 512 bytes of the static leg.
        for first in stride(from: 1, to: 40, by: 10) {
            #expect(try await pair.withdraw(peer: 1, objects: first...(first + 9)) == .accepted)
        }
        #expect(await pair.host.diagnosticsSnapshot().activeObjects == 24)

        var outcomes: [ProtocolProcessOutcome] = []
        for index in 25...40 { outcomes.append(try await pair.receive(peer: 2, object: index)) }
        for index in 1...40 { outcomes.append(try await pair.receive(peer: 3, object: index)) }
        #expect(outcomes.prefix(40).allSatisfy { $0 == .accepted })
        #expect(outcomes.suffix(16).allSatisfy {
            $0 == (kind == .coaty3 ? .accepted : .rejected(.capacityExceeded))
        })
        #expect(await pair.host.diagnosticsSnapshot().activeObjects == 64)
        await pair.host.close()
    }

    /// The diagnostic stream is the only place that reports a refused object.
    /// It holds 64 diagnostics, and each new peer object adds one too.
    @Test(.timeLimit(.minutes(1)))
    func refusedPeerObjectsAreVisibleInTheDiagnosticStream() async throws {
        var pair = try await ObjectCapacityPair<64>(.axoloty1)
        var diagnostics = await pair.host.diagnostics().makeAsyncIterator()
        var refusals = 0
        for peer in 1...3 {
            for index in 1...40 {
                _ = try await pair.receive(peer: peer, object: index)
                if await diagnostics.next()?.kind == .capacityExceeded { refusals += 1 }
            }
        }
        #expect(refusals == 56)
        let read = await pair.host.diagnosticsSnapshot()
        #expect(read.diagnosticsDropped == 0)
        #expect(read.dispatchSaturation == 0)
        await pair.host.close()

        // Without a reader, the 64 accepted objects fill the stream first.
        var unread = try await ObjectCapacityPair<64>(.axoloty1)
        _ = try await unread.receiveThreePeers()
        #expect(await unread.host.diagnosticsSnapshot().diagnosticsDropped == 56)
        await unread.host.close()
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
            #expect(receipt == (index <= 256 || profile == .coaty3JSON ? .accepted : .rejected(.capacityExceeded)))
        }
        #expect(await host.diagnosticsSnapshot().activeObjects == 256)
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
    private var runtime: StaticRuntime<capacity, 512>
    private let source: UUID16

    init(_ kind: ProtocolTraceTests.ObjectCapacityCase) async throws {
        let source = try #require(UUID16(parsing: "00000000-0000-4000-8000-000000000100"))
        let transport = TestTransport(wireProfile: kind.profile)
        let capacities = try RuntimeCapacities(protocolMaximumObjects: capacity)
        let host = AxolotyRuntime(
            definition: try (kind.hasPresence
                ? RuntimeBuilder(
                    sourceID: source, namespace: "capacity", capacities: capacities,
                    presence: RuntimePresenceConfiguration()
                )
                : RuntimeBuilder(sourceID: source, namespace: "capacity", capacities: capacities)).finish(),
            transport: transport,
            presence: RuntimePresenceEnvironment(clock: ParityClock().clock)
        )
        let definition = try StaticRuntimeDefinition<512>(
            registryID: ObjectID(uuid: source),
            wireCodec: WireCodec(profile: kind.profile),
            presencePolicy: kind.hasPresence ? .enabled : .disabled
        )
        try await host.start()

        // Nothing may throw from here on: a noncopyable value cannot be
        // destroyed while it is only partly initialized.
        self.kind = kind
        self.source = source
        self.transport = transport
        self.host = host
        runtime = StaticRuntime(
            definition: definition, routeClassifier: ExactProtocolRouteClassifier(externalRoute: "")
        )
    }

    /// Three peers advertise 40 objects each, one peer after the other.
    mutating func receiveThreePeers() async throws -> [ProtocolProcessOutcome] {
        var outcomes: [ProtocolProcessOutcome] = []
        for peer in 1...3 {
            for index in 1...40 { outcomes.append(try await receive(peer: peer, object: index)) }
        }
        return outcomes
    }

    mutating func receive(peer: Int, object index: Int) async throws -> ProtocolProcessOutcome {
        let object = try capacityObject(capacityObjectID(owner: peer, index: index), profile: kind.profile)
        let payload = try RuntimeWirePayload.advertiseEnvelope(
            object: object, leaseMS: kind.hasPresence ? 45_000 : nil, ownerEpoch: kind.hasPresence ? 1 : nil,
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

    /// Advertises on both legs. The static leg sends the bytes of the host,
    /// because only the host knows its owner epoch.
    mutating func advertiseOwn(_ index: Int) async throws -> ProtocolProcessOutcome {
        let transport = transport
        let id = try capacityObjectID(owner: 0, index: index)
        let object = try capacityObject(id, profile: kind.profile)
        let written = await transport.deliveredMessages().count
        let receipt: RuntimeReceipt
        var payload = try RuntimeWirePayload.advertiseEnvelope(object: object, profile: kind.profile)
        if kind.hasPresence {
            receipt = await host.advertise(objectID: id, object: object, leaseMS: 45_000)
            payload = try RuntimeWirePayload.advertiseEnvelope(
                object: object, leaseMS: 45_000, ownerEpoch: 1, profile: kind.profile
            )
        } else {
            receipt = await host.publish(.advertise(payload), nowMS: 0)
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
        let receipt = await host.publish(.deadvertise(payload), nowMS: 0)
        #expect(receipt == .accepted)
        try check(send(.deadvertise, payload: payload), receipt, await host.conformanceObservation())
        try await waitUntil("the withdrawal") { await transport.deliveredMessages().count == written + 1 }
    }

    private mutating func send(_ capability: ProtocolCapability, payload: [UInt8]) -> ProtocolProcessOutcome {
        payload.withUnsafeBufferPointer { bytes in
            guard let operation = try? ProtocolLocalOperation(
                capability: capability, sourceID: source,
                payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
            ) else { return .rejected(.malformedPayload) }
            return runtime.send(operation, nowMS: 0)
        }
    }

    private mutating func receive(
        _ capability: ProtocolCapability, from peer: Int, payload: [UInt8]
    ) async throws -> ProtocolProcessOutcome {
        let route = try CoatyRoute.route(
            for: ProtocolRoutingKey(capability: capability, sourceID: capacityObjectID(owner: peer, index: 0)),
            namespace: "capacity",
            eventTypeFilter: capability == .advertise ? Array("CoatyObject".utf8) : nil,
            profile: kind.profile
        )
        let receipt = await host.receive(.profile(route: route, payload: payload, nowMS: 0))
        let outcome = Array(route.utf8).withUnsafeBufferPointer { topic in
            payload.withUnsafeBufferPointer { bytes in
                runtime.receive(
                    topic: ByteSlice(bytes: topic.baseAddress!, length: topic.count),
                    payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count),
                    nowMS: 0
                )
            }
        }
        try check(outcome, receipt, await host.conformanceObservation())
        return outcome
    }

    private mutating func check(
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
    }
}

private func capacityObjectID(owner: Int, index: Int) throws -> UUID16 {
    let digits = String(1_000_000 * (owner + 1) + index)
    let suffix = String(repeating: "0", count: 12 - digits.count) + digits
    return try #require(UUID16(parsing: "11111111-1111-4111-8111-\(suffix)"))
}

private func capacityObject(_ id: UUID16, profile: WireProfile) throws -> [UInt8] {
    var output = [UInt8](repeating: 0, count: 256)
    let length = try output.withUnsafeMutableBufferPointer { buffer throws(WireEncodeError) -> Int in
        var writer = WireCodec(profile: profile).writer(buffer: buffer.baseAddress!, capacity: buffer.count)
        try writer.beginObject()
        try writer.writeUUIDField("objectId", id)
        for (key, value) in [("coreType", "CoatyObject"), ("objectType", "coaty.CoatyObject")] as [(StaticString, StaticString)] {
            try writer.writeComma()
            try writer.writeStringField(key, ByteSlice(bytes: value.utf8Start, length: value.utf8CodeUnitCount))
        }
        try writer.endObject()
        return writer.position
    }
    return Array(output.prefix(length))
}
