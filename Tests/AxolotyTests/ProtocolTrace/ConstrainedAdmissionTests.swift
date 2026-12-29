// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

@_spi(AxolotyExperimental) @testable import Axoloty
import AxolotyObjectModel
@_spi(AxolotyExperimental) @_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@_spi(AxolotyExperimental) import AxolotyStaticRuntime
import AxolotyTestSupport
import AxolotyWire
import Testing

struct ConstrainedAdmissionProtocolTraceTests {
    private static let profiles: [WireProfile] = [.coaty3JSON, .axoloty1CBOR]
    private static let peer = UUID16(parsing: "00000000-0000-4000-8000-000000000001")!
    private static let sensor = "axoloty-embedded"

    private func advertise(_ id: UUID16, type: String, profile: WireProfile) -> [UInt8] {
        ResponderValue.object([("object", .object([
            ("objectId", .text(CoatyRoute.uuidString(id))),
            ("coreType", .text("CoatyObject")), ("objectType", .text(type))
        ]))]).bytes(profile)
    }

    private func host(
        _ transport: TestTransport, namespace: String, roles: ProtocolCapabilities, slots: Int = 2,
        managed: Bool = false, clock: PresenceTestClock = PresenceTestClock()
    ) throws -> AxolotyRuntime {
        let limits = try RuntimeCapacities(
            dispatch: slots, protocolMaximumPayloadBytes: 512, protocolMaximumTopicBytes: 128,
            protocolMaximumObjects: 1, protocolMaximumPendingCorrelations: 1, protocolCapabilities: roles
        ).enforcingPublicationLimits()
        return AxolotyRuntime(
            definition: try (managed
                ? RuntimeBuilder(sourceID: .zero, namespace: namespace, capacities: limits, presence: RuntimePresenceConfiguration())
                : RuntimeBuilder(sourceID: .zero, namespace: namespace, capacities: limits)).finish(),
            transport: transport, presence: RuntimePresenceEnvironment(clock: clock.clock)
        )
    }

    private func device<let slots: Int>(
        _ profile: WireProfile, namespace: String, roles: ProtocolCapabilities, managed: Bool = false
    ) throws -> StaticRuntime<slots, 512> {
        try StaticRuntime(
            definition: StaticRuntimeDefinition(
                registryID: ObjectID(uuid: .zero), capabilities: roles, maximumObjects: 1,
                maximumPendingCorrelations: 1, wireCodec: WireCodec(profile: profile),
                presencePolicy: managed ? .enabled : .disabled
            ),
            routeClassifier: ExactProtocolRouteClassifier(externalRoute: ""),
            routeBudget: ProtocolRouteBudget(namespaceBytes: namespace.utf8.count, maximumBytes: 128)
        )
    }

    private func receive<let slots: Int>(
        _ runtime: inout StaticRuntime<slots, 512>, _ route: String, _ payload: [UInt8]
    ) -> ProtocolProcessOutcome {
        Array(route.utf8).withUnsafeBufferPointer { topic in
            payload.withUnsafeBufferPointer { bytes in
                runtime.receive(topic: ByteSlice(bytes: topic.baseAddress!, length: topic.count),
                    payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count), nowMS: 1)
            }
        }
    }

    @Test("B2 rejects an impossible role before transport startup or correlation admission", arguments: profiles)
    func discoverRefusal(_ profile: WireProfile) async throws {
        let namespace = String(repeating: "n", count: profile == .coaty3JSON ? 43 : 41)
        let key = try ProtocolRoutingKey(capability: .discover, sourceID: .zero, correlationID: Self.peer)
        let route = try CoatyRoute.route(for: key, namespace: namespace, profile: profile)
        #expect(route.utf8.count == 129)
        let roles = ProtocolCapabilities(.discover, .resolve)
        let transport = TestTransport(wireProfile: profile)
        let runtime = try host(transport, namespace: namespace, roles: roles)
        do {
            try await runtime.start()
            Issue.record("Impossible Discover composition started")
            await runtime.stop()
        } catch let error as AxolotyError {
            guard case .invalidConfiguration("protocolMaximumTopicBytes", let reason) = error else {
                Issue.record("Unexpected startup failure \(error)")
                return
            }
            #expect(reason.contains("discover") && reason.contains("129") && reason.contains("128"))
        }
        #expect(await transport.startCount() == 0)
        do {
            let _: StaticRuntime<2, 512> = try device(profile, namespace: namespace, roles: roles)
            Issue.record("Impossible static Discover composition started")
        } catch let error as ProtocolRouteError {
            #expect(error == .route(.discover, required: 129, limit: 128))
        }

        // Bypass startup to test atomic rejection at the production processor.
        var processor = ProtocolProcessor<2>(capabilities: roles, wireCodec: WireCodec(profile: profile))
        processor.routeBudget = try ProtocolRouteBudget(namespaceBytes: namespace.utf8.count, maximumBytes: 128)
        var sink = ReusableProtocolActionSink(capacity: 2)
        let before = processor.state
        try ResponderValue.object([]).bytes(profile).withUnsafeBufferPointer { buffer in
            let payload = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            let result = processor.processOutbound(.discover(
                sourceID: .zero, correlationID: Self.peer, payload: payload, requestTimeoutMS: 500
            ), sink: &sink)
            #expect(result == .rejected(.capacityExceeded))
            let routeBytes: [UInt8] = Array(route.utf8)
            try routeBytes.withUnsafeBufferPointer { topic in
                let view = TopicView(topicBytes: topic.baseAddress!, length: topic.count)
                do throws(ProtocolError) {
                    _ = try BorrowedProtocolFrame(topic: view, payload: payload, maximumTopicLength: 128)
                    Issue.record("Constrained parser accepted an oversized route")
                } catch {
                    #expect(error.code == .malformedFrame)
                }
                let parsed = try BorrowedProtocolFrame(topic: view, payload: payload, maximumTopicLength: 256)
                let outcome = processor.processInbound(.profile(parsed), nowMS: 1, sink: &sink)
                #expect(outcome == .rejected(.capacityExceeded))
            }
        }
        #expect(processor.state == before)
        #expect(sink.count == 0)
    }

    @Test("B4 rejects injected Discover and accepts a 94-byte Channel on the same binding", arguments: profiles)
    func channelControl(_ profile: WireProfile) async throws {
        let namespace = String(repeating: "n", count: profile == .coaty3JSON ? 43 : 41)
        let roles = ProtocolCapabilities(.channel)
        let runtime = try host(TestTransport(wireProfile: profile), namespace: namespace, roles: roles)
        var board: StaticRuntime<2, 512> = try device(profile, namespace: namespace, roles: roles)
        try await runtime.start()
        defer { await runtime.stop() }
        let oversized = try CoatyRoute.route(
            for: ProtocolRoutingKey(capability: .discover, sourceID: Self.peer, correlationID: .zero),
            namespace: namespace, profile: profile
        )
        let channel = try CoatyRoute.route(
            for: ProtocolRoutingKey(capability: .channel, sourceID: Self.peer),
            namespace: namespace, eventTypeFilter: [120], profile: profile
        )
        #expect(channel.utf8.count == 94)
        let payload = ResponderValue.object([]).bytes(profile)
        let before = await runtime.conformanceObservation()
        let state = board.state
        #expect(await runtime.receive(.profile(route: oversized, payload: payload, nowMS: 1)) == .rejected(.capacityExceeded))
        #expect(receive(&board, oversized, payload) == .rejected(.capacityExceeded))
        #expect(await runtime.conformanceObservation() == before)
        #expect(board.state == state && board.actionCount == 0)
        #expect(await runtime.receive(.profile(route: channel, payload: payload, nowMS: 1)) == .accepted)
        #expect(receive(&board, channel, payload) == .accepted)
        #expect(await runtime.conformanceObservation().actions.count == 1)
        #expect(board.actionCount == 1)
    }

    @Test("B3 reserves both publications before evicting a peer", arguments: profiles)
    func advertisementBatch(_ profile: WireProfile) async throws {
        var one: StaticRuntime<1, 512> = try device(profile, namespace: Self.sensor, roles: .coatyCore3)
        try await checkPair(&one, profile: profile, over: false)
        for over in [true, false] {
            var two: StaticRuntime<2, 512> = try device(profile, namespace: Self.sensor, roles: .coatyCore3)
            try await checkPair(&two, profile: profile, over: over)
        }
    }

    @Test("S1 a refused local batch leaves a peer lease to expire")
    func trackingBatchRefusal() async throws {
        var one: StaticRuntime<1, 512> = try device(.axoloty1CBOR, namespace: Self.sensor, roles: .coatyCore3, managed: true)
        try await checkPair(&one, profile: .axoloty1CBOR, over: false, managed: true)
        for over in [true, false] {
            var two: StaticRuntime<2, 512> = try device(.axoloty1CBOR, namespace: Self.sensor, roles: .coatyCore3, managed: true)
            try await checkPair(&two, profile: .axoloty1CBOR, over: over, managed: true)
        }
    }

    private func checkPair<let slots: Int>(
        _ board: inout StaticRuntime<slots, 512>, profile: WireProfile, over: Bool, managed: Bool = false
    ) async throws {
        let transport = TestTransport(wireProfile: profile)
        let clock = PresenceTestClock(nowMS: 1)
        let runtime = try host(transport, namespace: Self.sensor, roles: .coatyCore3, slots: slots, managed: managed, clock: clock)
        try await runtime.start()
        defer { await runtime.stop() }
        let type = String(repeating: "t", count: (profile == .coaty3JSON ? 61 : 59) + (over ? 1 : 0))
        let key = try ProtocolRoutingKey(capability: .advertise, sourceID: .zero)
        let secondary = try CoatyRoute.route(for: key, namespace: Self.sensor,
            eventTypeFilter: Array(type.utf8), eventTypeFilterKind: .objectType, profile: profile)
        #expect(secondary.utf8.count == (over ? 129 : 128))
        let route = try CoatyRoute.route(for: ProtocolRoutingKey(capability: .advertise, sourceID: Self.peer),
            namespace: Self.sensor, eventTypeFilter: Array("CoatyObject".utf8), profile: profile)
        #expect(route.utf8.count == (profile == .coaty3JSON ? 77 : 79))
        let incoming = try managed ? RuntimeWirePayload.advertiseEnvelope(
            object: presenceObject(Self.peer), leaseMS: 45_000, ownerEpoch: 1, profile: profile
        ) : advertise(Self.peer, type: "coaty.CoatyObject", profile: profile)
        #expect(receive(&board, route, incoming) == .accepted)
        #expect(await runtime.receive(.profile(route: route, payload: incoming, nowMS: 1)) == .accepted)
        board.drain { _ in }
        let before = board.state
        let observed = await runtime.conformanceObservation()
        #expect(observed.state.activeObjectIDs == [Self.peer])
        let local = advertise(.zero, type: type, profile: profile)
        let result = local.withUnsafeBufferPointer { bytes in
            board.send(.advertise(sourceID: .zero, payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)))
        }
        let receipt = await runtime.publish(.advertise(local), nowMS: 1)
        var actions: [OwnedProtocolAction] = []
        board.drain { actions.append($0.owned()) }
        let after = await runtime.conformanceObservation()
        #expect(after.actions == actions)
        var state = ProtocolFixedStateSnapshot<slots>()
        board.copyState(into: &state)
        if over || slots == 1 {
            #expect(result == .rejected(.capacityExceeded))
            #expect(receipt == .rejected(.capacityExceeded))
            #expect(board.state == before)
            #expect(after.state == observed.state)
            #expect(state.activeObjectIDs[0] == Self.peer)
            #expect(actions.isEmpty)
            #expect(await transport.sentCount() == 0)
        } else {
            #expect(result == .accepted)
            #expect(receipt == .accepted)
            #expect(actions.count == 2)
            #expect(state.activeObjectIDs[0] == .zero)
            #expect(after.state.activeObjectIDs == [.zero])
            try await waitUntil("both routes published") { await transport.sentCount() == 2 }
            let sent = await transport.deliveredMessages()
            let primary = try CoatyRoute.route(for: key, namespace: Self.sensor,
                eventTypeFilter: Array("CoatyObject".utf8), profile: profile)
            #expect(sent.map(\.route) == [primary, secondary])
            #expect(sent.map(\.payload) == [local, local])
        }
        if managed {
            let remains = over || slots == 1
            let rows = try #require(await runtime.peerTrackingSnapshot()).objects
            #expect(rows.map(\.objectID) == (remains ? [Self.peer] : []))
            #expect(rows.first?.hasPresenceLease == (remains ? true : nil))
            let expired = board.expirePresence(nowMS: 45_001)
            #expect(expired?.objectID == (remains ? Self.peer : nil))
            try await clock.tick(at: 45_001)
            #expect(await runtime.peerTrackingSnapshot()?.objects.isEmpty == true)
            #expect(await runtime.diagnosticsSnapshot().activeObjects == (remains ? 0 : 1))
        }
    }

    @Test("B1/B2 accept both exact bounds and recover after a payload refusal", arguments: profiles)
    func payloadBoundary(_ profile: WireProfile) async throws {
        let namespace = String(repeating: "n", count: profile == .coaty3JSON ? 42 : 40)
        let roles = ProtocolCapabilities(.discover, .resolve)
        let transport = TestTransport(wireProfile: profile)
        let runtime = try host(transport, namespace: namespace, roles: roles)
        var board: StaticRuntime<2, 512> = try device(profile, namespace: namespace, roles: roles)
        try await runtime.start()
        defer { await runtime.stop() }
        let route = try CoatyRoute.route(
            for: ProtocolRoutingKey(capability: .discover, sourceID: Self.peer, correlationID: .zero),
            namespace: namespace, profile: profile
        )
        #expect(route.utf8.count == 128)
        func encoded(_ count: Int) -> [UInt8] {
            let padding = String(repeating: "x", count: count)
            return ResponderValue.object([("objectTypes", .types(DiscoverProbe.name, padding))]).bytes(profile)
        }
        let padding = 512 - (encoded(475).count - 475)
        let fits = encoded(padding)
        let over = encoded(padding + 1)
        #expect(fits.count == 512 && over.count == 513)
        let before = await runtime.conformanceObservation()
        let state = board.state
        #expect(receive(&board, route, over) == .rejected(.capacityExceeded))
        #expect(await runtime.receive(.profile(route: route, payload: over, nowMS: 1)) == .rejected(.capacityExceeded))
        #expect(await runtime.conformanceObservation() == before)
        #expect(board.actionCount == 0 && board.state == state)
        for payload in [ResponderValue.object([]).bytes(profile), fits] {
            #expect(receive(&board, route, payload) == .accepted)
            #expect(await runtime.receive(.profile(route: route, payload: payload, nowMS: 1)) == .accepted)
            var actions: [OwnedProtocolAction] = []
            board.drain { actions.append($0.owned()) }
            #expect(actions.count == 1)
            #expect(await runtime.conformanceObservation().actions == actions)
        }
        for payload in [over, fits] {
            let receipt = await runtime.request(.discover(correlationID: Self.peer, payload: payload, timeoutMS: 500), nowMS: 1)
            let result = payload.withUnsafeBufferPointer { bytes in
                board.send(.discover(sourceID: .zero, correlationID: Self.peer,
                    payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count), requestTimeoutMS: 500), nowMS: 1)
            }
            let observation = await runtime.conformanceObservation()
            var actions: [OwnedProtocolAction] = []
            board.drain { actions.append($0.owned()) }
            #expect(observation.actions == actions)
            if payload.count == 513 {
                #expect(receipt == .rejected(.capacityExceeded))
                #expect(result == .rejected(.capacityExceeded))
                #expect(actions.isEmpty && observation.state.pendingCorrelationIDs.isEmpty)
            } else {
                #expect(receipt == .accepted)
                #expect(result == .accepted)
                #expect(actions.count == 1 && observation.state.pendingCorrelationIDs == [Self.peer])
            }
        }
    }

    @Test("Known lifecycle routes and encoded envelopes must fit before transport start", arguments: profiles)
    func startup(_ profile: WireProfile) async throws {
        let identity = try RuntimeIdentity(id: .zero, name: "bounded")
        let payload = try RuntimeLifecyclePayload.advertise(identity, profile: profile)
        let key = try ProtocolRoutingKey(capability: .advertise, sourceID: .zero)
        let required = try CoatyRoute.route(for: key, namespace: Self.sensor,
            eventTypeFilter: Array("Identity".utf8), profile: profile).utf8.count
        for (routeLimit, payloadLimit) in [(required - 1, 512), (128, payload.count - 1), (required, payload.count)] {
            let limits = try RuntimeCapacities(
                protocolMaximumPayloadBytes: payloadLimit, protocolMaximumTopicBytes: routeLimit,
                protocolCapabilities: ProtocolCapabilities(.advertise, .deadvertise)
            ).enforcingPublicationLimits()
            let transport = TestTransport(wireProfile: profile)
            let runtime = AxolotyRuntime(
                definition: try RuntimeBuilder(identity: identity, namespace: Self.sensor, capacities: limits).finish(),
                transport: transport
            )
            if routeLimit == required && payloadLimit == payload.count {
                try await runtime.start()
                #expect(await transport.startCount() == 1)
                await runtime.stop()
            } else {
                do {
                    try await runtime.start()
                    Issue.record("Oversize lifecycle started")
                    await runtime.stop()
                } catch let error as AxolotyError {
                    guard case let .invalidConfiguration(_, reason) = error else {
                        Issue.record("Unexpected start error \(error)")
                        continue
                    }
                    #expect(reason.contains("advertise"))
                    #expect(reason.contains(String(routeLimit < required ? required : payload.count)))
                }
                #expect(await transport.startCount() == 0)
            }
        }
    }

}

extension ConstrainedAdmissionProtocolTraceTests {
    @Test("P7 response family, cancellation, retained duplicate and immediate reuse", arguments: profiles)
    func ledger(_ profile: WireProfile) async throws {
        let transport = TestTransport(wireProfile: profile)
        let runtime = try host(transport, namespace: Self.sensor, roles: .coatyCore3)
        var board: StaticRuntime<2, 512> = try device(profile, namespace: Self.sensor, roles: .coatyCore3)
        try await runtime.start()
        defer { await runtime.stop() }
        let empty = ResponderValue.object([]).bytes(profile)
        for id in [UUID16.zero, Self.peer] {
            let receipt = await runtime.request(.discover(correlationID: id, payload: empty, timeoutMS: 500), nowMS: 1)
            let result = empty.withUnsafeBufferPointer { bytes in
                board.send(.discover(sourceID: .zero, correlationID: id,
                    payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count), requestTimeoutMS: 500), nowMS: 1)
            }
            #expect(result == .accepted && receipt == .accepted)
            let sent = await runtime.conformanceObservation()
            #expect(sent.state.pendingCorrelationIDs == [id])
            var publications: [OwnedProtocolAction] = []
            board.drain { publications.append($0.owned()) }
            #expect(publications.count == 1 && publications == sent.actions)
            if id == Self.peer { break }
            try await waitUntil("first request sent") { await transport.sentCount() == 1 }
            let reply = ResponderValue.object([("object", .object([]))]).bytes(profile)
            for step in 0..<4 {
                if step == 3 {
                    #expect(await runtime.cancel(correlationID: id))
                    let cancelled = board.cancel(correlationID: id)
                    #expect(cancelled)
                }
                let key = try ProtocolRoutingKey(
                    capability: step == 0 ? .complete : .resolve, sourceID: Self.peer,
                    correlationID: step == 1 ? Self.peer : id
                )
                let route = try CoatyRoute.route(for: key, namespace: Self.sensor, profile: profile)
                let payload = step == 0 ? empty : reply
                let outcome = receive(&board, route, payload)
                let received = await runtime.receive(.profile(route: route, payload: payload, nowMS: 1))
                var actions: [OwnedProtocolAction] = []
                board.drain { actions.append($0.owned()) }
                #expect(await runtime.conformanceObservation().actions == actions)
                if step == 2 {
                    #expect(outcome == .accepted && received == .accepted)
                    #expect(actions.count == 1)
                } else {
                    let code: ProtocolError.Code = step == 3 ? .duplicate : .correlationMismatch
                    #expect(outcome == .rejected(code))
                    #expect(received == .rejected(.protocol(code)))
                    #expect(actions.isEmpty)
                }
            }
        }
    }

    @Test("P6 secondary first, primary duplicate and same-epoch refresh",
          arguments: ProtocolTraceTests.ObjectCapacityCase.allCases)
    func refresh(_ kind: ProtocolTraceTests.ObjectCapacityCase) async throws {
        let profile = kind.profile
        let limits = try RuntimeCapacities(
            protocolMaximumPayloadBytes: 512, protocolMaximumTopicBytes: 128, protocolMaximumObjects: 1
        ).enforcingPublicationLimits()
        let builder = try kind.hasPresence
            ? RuntimeBuilder(sourceID: .zero, namespace: Self.sensor, capacities: limits, presence: RuntimePresenceConfiguration())
            : RuntimeBuilder(sourceID: .zero, namespace: Self.sensor, capacities: limits)
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: TestTransport(wireProfile: profile))
        let definition = try StaticRuntimeDefinition<512>(
            registryID: ObjectID(uuid: .zero), maximumObjects: 1, wireCodec: WireCodec(profile: profile),
            presencePolicy: kind.hasPresence ? .enabled : .disabled
        )
        var board = try StaticRuntime<2, 512>(
            definition: definition, routeClassifier: ExactProtocolRouteClassifier(externalRoute: ""),
            routeBudget: ProtocolRouteBudget(namespaceBytes: Self.sensor.utf8.count, maximumBytes: 128)
        )
        try await runtime.start()
        defer { await runtime.stop() }
        let key = try ProtocolRoutingKey(capability: .advertise, sourceID: Self.peer)
        let secondary = try CoatyRoute.route(for: key, namespace: Self.sensor,
            eventTypeFilter: Array("T".utf8), eventTypeFilterKind: .objectType, profile: profile)
        let primary = try CoatyRoute.route(for: key, namespace: Self.sensor,
            eventTypeFilter: Array("CoatyObject".utf8), profile: profile)
        let object = ResponderValue.object([
            ("objectId", .text(CoatyRoute.uuidString(Self.peer))),
            ("coreType", .text("CoatyObject")), ("objectType", .text("T"))
        ]).bytes(profile)
        let payload = try RuntimeWirePayload.advertiseEnvelope(
            object: object, leaseMS: kind.hasPresence ? 45_000 : nil, ownerEpoch: kind.hasPresence ? 1 : nil, profile: profile
        )
        for (step, route) in [secondary, primary, primary].enumerated() {
            let result = receive(&board, route, payload)
            let receipt = await runtime.receive(.profile(route: route, payload: payload, nowMS: 1))
            var actions: [OwnedProtocolAction] = []
            board.drain { actions.append($0.owned()) }
            let observed = await runtime.conformanceObservation()
            #expect(observed.actions == actions)
            #expect(observed.state.activeObjectIDs == (step == 0 ? [] : [Self.peer]))
            if step == 0 {
                #expect(receipt == .ignored && result == .ignored)
                #expect(actions.isEmpty)
            } else if step == 2 && kind == .axoloty1 {
                #expect(receipt == .rejected(.protocol(.duplicate)))
                #expect(result == .rejected(.duplicate))
                #expect(actions.isEmpty)
            } else {
                #expect(receipt == .accepted && result == .accepted)
                #expect(actions.count == (step == 2 && kind.hasPresence ? 0 : 1))
            }
        }
    }

    @Test("A responder requires its reply family and sends at the exact route limit", arguments: profiles)
    func responder(_ profile: WireProfile) async throws {
        let namespace = String(repeating: "n", count: profile == .coaty3JSON ? 42 : 40)
        let reply = ResponderValue.object([("object", .object([]))]).bytes(profile)
        for supported in [false, true] {
            let limits = try RuntimeCapacities(
                protocolMaximumPayloadBytes: 512, protocolMaximumTopicBytes: 128,
                protocolCapabilities: supported ? ProtocolCapabilities(.discover, .resolve) : ProtocolCapabilities(.discover)
            ).enforcingPublicationLimits()
            var builder = try RuntimeBuilder(sourceID: .zero, namespace: namespace, capacities: limits)
            try builder.respond(to: ProtocolCapability.discover) { _ in .response(reply) }
            let transport = TestTransport(wireProfile: profile)
            let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
            if !supported {
                do {
                    try await runtime.start()
                    Issue.record("Responder started without Resolve")
                    await runtime.stop()
                } catch let error as AxolotyError {
                    guard case .invalidConfiguration("protocolCapabilities", let reason) = error else {
                        Issue.record("Unexpected role error \(error)")
                        continue
                    }
                    #expect(reason.contains("resolve"))
                }
                #expect(await transport.startCount() == 0)
                continue
            }
            try await runtime.start()
            defer { await runtime.stop() }
            let route = try CoatyRoute.route(
                for: ProtocolRoutingKey(capability: .discover, sourceID: Self.peer, correlationID: Self.peer),
                namespace: namespace, profile: profile
            )
            let request = ResponderValue.object([]).bytes(profile)
            #expect(await runtime.receive(.profile(route: route, payload: request, nowMS: 1)) == .accepted)
            try await waitUntil("Resolve sent") { await transport.sentCount() == 1 }
            let sent = await transport.deliveredMessages()
            #expect(sent.first?.route.utf8.count == 128)
            #expect(sent.first?.payload == reply)
        }
    }

    @Test("Carrier failure follows admission, offline queue still rejects impossible routes")
    func offline() async throws {
        let transport = TestTransport()
        let runtime = try host(transport, namespace: Self.sensor, roles: .coatyCore3)
        try await runtime.start()
        defer { await runtime.stop() }
        await transport.failNextPublication()
        let short = RuntimeOneWayOperation.channel(identifier: "x", payload: Array("{}".utf8))
        #expect(await runtime.publish(short) == .accepted)
        try await waitUntil("carrier failure reaches the runtime") { await runtime.state() == .reconnecting }
        #expect(await transport.sentCount() == 1)
        #expect(await transport.deliveredMessages().isEmpty)
        let over = advertise(.zero, type: String(repeating: "t", count: 62), profile: .coaty3JSON)
        #expect(await runtime.publish(.advertise(over)) == .rejected(.capacityExceeded))
        #expect(await runtime.publish(short) == .accepted)
        await runtime.reconnect()
        try await waitUntil("replay and queued control sent") { await transport.deliveredMessages().count == 2 }
        #expect(await runtime.conformanceObservation().state.activeObjectIDs.isEmpty)
    }

    @Test("JSON filter length is measured after decoding and default ingress stays independent")
    func escapedFilter() async throws {
        let type = String(repeating: "t", count: 60) + #"\u0074"#
        let budget = try ProtocolRouteBudget(namespaceBytes: Self.sensor.utf8.count, maximumBytes: 128)
        let codec = WireCodec(profile: .coaty3JSON, maximumPayloadBytes: 512)
        for suffix in ["", "t"] {
            let payload = advertise(.zero, type: type + suffix, profile: .coaty3JSON)
            payload.withUnsafeBufferPointer { buffer in
                let bytes = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
                do throws(ProtocolRouteError) {
                    let count = try budget.checkAdvertisement(bytes, codec: codec)
                    #expect(suffix.isEmpty && count == 2)
                } catch {
                    #expect(!suffix.isEmpty)
                    #expect(error == .route(.advertise, required: 129, limit: 128))
                }
            }
        }
        let limits = try RuntimeCapacities(protocolMaximumTopicBytes: 128)
        let transport = TestTransport()
        let runtime = AxolotyRuntime(
            definition: try RuntimeBuilder(sourceID: .zero, namespace: Self.sensor, capacities: limits).finish(),
            transport: transport
        )
        try await runtime.start()
        defer { await runtime.stop() }
        let over = advertise(.zero, type: type + "t", profile: .coaty3JSON)
        #expect(await runtime.publish(.advertise(over)) == .accepted)
        try await waitUntil("default publication ignores ingress topic bound") { await transport.sentCount() == 2 }
        #expect(await transport.deliveredMessages().last?.route.utf8.count == 129)
    }
}
