// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire

/// A lost peer's Associate entries hold their fixed slots until a local
/// transport reset. A graceful stop, or a broker last will on an unclean
/// disconnect, delivers a Deadvertise for the lost peer's advertised objects.
/// Removing those objects must release the association endpoints they owned so
/// the slots become reusable and observers learn the actor's IoState is false.
/// Unclean loss without any Deadvertise remains #1060's soft-state presence
/// work; these tests pin the absence signal the protocol already has.
extension ProtocolProcessorTests {
    private static let releasedSource = "00000000-0000-4000-8000-0000000000a1"
    private static let releasedActor = "00000000-0000-4000-8000-0000000000a2"
    private static let liveSource = "00000000-0000-4000-8000-0000000000b1"
    private static let liveActor = "00000000-0000-4000-8000-0000000000b2"
    private static let freshSource = "00000000-0000-4000-8000-0000000000c1"

    private static func advertises(_ source: String, coreType: String = "IoSource") -> String {
        """
        {"object":{"objectId":"\(source)","coreType":"\(coreType)","objectType":"coaty.\(coreType)","name":"endpoint"}}
        """
    }

    private static func associate(_ source: String, _ actor: String) -> String {
        """
        {"ioSourceId":"\(source)","ioActorId":"\(actor)","associatingRoute":"coaty/3/io/route"}
        """
    }

    private static func advertise(
        _ source: String,
        coreType: String = "IoSource",
        into processor: inout ProtocolProcessor<2>
    ) throws {
        try withBorrowedFrame(
            topic: "coaty/3/test/ADV:CoatyObject/\(source)",
            payload: advertises(source, coreType: coreType)
        ) { frame in
            var sink = InlineProtocolActionSink<4>()
            #expect(processor.processInbound(.profile(frame), nowMS: 1, sink: &sink) == .accepted)
        }
    }

    private static func associate<let capacity: Int>(
        _ source: String,
        _ actor: String,
        into processor: inout ProtocolProcessor<capacity>,
        _ body: (ProtocolProcessOutcome) -> Void = { _ in }
    ) throws {
        try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: associate(source, actor)
        ) { frame in
            var sink = InlineProtocolActionSink<4>()
            body(processor.processInbound(.profile(frame), nowMS: 2, sink: &sink))
        }
    }

    private static func deadvertise(
        _ object: String,
        from source: String,
        into processor: inout ProtocolProcessor<2>,
        _ body: (ProtocolProcessOutcome, borrowing InlineProtocolActionSink<8>) -> Void
    ) throws {
        try withBorrowedFrame(
            topic: "coaty/3/test/DAD/\(source)",
            payload: "{\"objectIds\":[\"\(object)\"]}"
        ) { frame in
            var sink = InlineProtocolActionSink<8>()
            let outcome = processor.processInbound(.profile(frame), nowMS: 3, sink: &sink)
            body(outcome, sink)
        }
    }

    @Test("ending a refused external route removes only the association that still uses it")
    func endAssociationMatchesRoute() throws {
        let source = UUID16(parsing: Self.liveSource)!
        let actor = UUID16(parsing: Self.liveActor)!
        var processor = ProtocolProcessor<2>()
        advertiseLocalEndpoint(Self.liveActor, into: &processor)
        let payload = """
        {"ioSourceId":"\(Self.liveSource)","ioActorId":"\(Self.liveActor)","associatingRoute":"external/io-b"}
        """
        func associate(_ processor: inout ProtocolProcessor<2>, expecting expected: ProtocolProcessOutcome) throws {
            try withBorrowedFrame(topic: "coaty/3/test/ASC:test-context/\(Self.liveSource)", payload: payload) { frame in
                var sink = InlineProtocolActionSink<4>()
                let outcome = processor.processInbound(
                    .profile(frame), nowMS: 1, classifier: MultiExternalRouteClassifier(), sink: &sink
                )
                #expect(outcome == expected)
            }
        }
        try associate(&processor, expecting: .accepted)
        try associate(&processor, expecting: .ignored)

        let before = processor.state
        let otherRoute = processor.endAssociation(
            sourceID: source, actorID: actor, externalRoute: protocolSlice("external/io-a")
        )
        let otherPair = processor.endAssociation(
            sourceID: actor, actorID: source, externalRoute: protocolSlice("external/io-b")
        )
        #expect(!otherRoute && !otherPair)
        #expect(processor.state == before)

        let ended = processor.endAssociation(
            sourceID: source, actorID: actor, externalRoute: protocolSlice("external/io-b")
        )
        #expect(ended)
        #expect(processor.state.activeAssociations == 0)
        #expect(processor.state.generation == before.generation + 1)
        try associate(&processor, expecting: .accepted)
    }

    @Test("a lost peer's deadvertise releases its association slots")
    func deadvertiseReleasesAssociationSlots() throws {
        var processor = ProtocolProcessor<2>()
        advertiseLocalEndpoint(Self.releasedActor, into: &processor)
        try Self.advertise(Self.releasedSource, into: &processor)
        try Self.associate(Self.releasedSource, Self.releasedActor, into: &processor)
        try Self.associate(Self.liveSource, Self.releasedActor, into: &processor)
        #expect(processor.state.activeAssociations == 2)

        // A lost peer keeps its row until this release, so the table saturates.
        try Self.associate(Self.freshSource, Self.releasedActor, into: &processor) { outcome in
            #expect(outcome == .rejected(.capacityExceeded))
        }
        #expect(processor.state.activeAssociations == 2)

        try Self.deadvertise(Self.releasedSource, from: Self.releasedSource, into: &processor) { outcome, _ in
            #expect(outcome == .accepted)
        }
        #expect(processor.state.activeAssociations == 1)
        #expect(processor.ioAssociationState(forSource: UUID16(parsing: Self.releasedSource)!).hasAssociations == false)
        #expect(processor.ioAssociationState(forSource: UUID16(parsing: Self.liveSource)!).hasAssociations == true)
        #expect(processor.ioAssociationState(forActor: UUID16(parsing: Self.releasedActor)!).associationCount == 1)

        try Self.associate(Self.freshSource, Self.releasedActor, into: &processor) { outcome in
            #expect(outcome == .accepted)
        }
        #expect(processor.state.activeAssociations == 2)
    }

    @Test("a deadvertise reports the released association")
    func deadvertiseReleaseReportsObservers() throws {
        var processor = ProtocolProcessor<2>()
        advertiseLocalEndpoint(Self.releasedActor, into: &processor)
        try Self.advertise(Self.releasedSource, into: &processor)
        try Self.associate(Self.releasedSource, Self.releasedActor, into: &processor)

        try Self.deadvertise(Self.releasedSource, from: Self.releasedSource, into: &processor) { outcome, sink in
            #expect(outcome == .accepted)
            #expect(sink.count == 2)
            guard case .deliver(let delivered) = sink[0] else {
                Issue.record("deadvertise was not delivered")
                return
            }
            #expect(delivered.routingKey.capability == .deadvertise)
            guard case .associationChanged(let transition) = sink[1] else {
                Issue.record("released association was not reported")
                return
            }
            #expect(transition.change == .removed)
            #expect(transition.sourceID == UUID16(parsing: Self.releasedSource))
            #expect(transition.actorID == UUID16(parsing: Self.releasedActor))
            #expect(transition.delivery.routingKey.capability == .deadvertise)
            #expect(transition.routeClassification == .coaty)
        }
    }

    @Test("a deadvertise releases associations owned by either endpoint")
    func deadvertiseReleasesActorEndpointAssociations() throws {
        var processor = ProtocolProcessor<2>()
        advertiseLocalEndpoint(Self.releasedSource, coreType: "IoSource", into: &processor)
        try Self.advertise(Self.releasedActor, coreType: "IoActor", into: &processor)
        try Self.associate(Self.releasedSource, Self.releasedActor, into: &processor)
        #expect(processor.state.activeAssociations == 1)

        try Self.deadvertise(Self.releasedActor, from: Self.releasedActor, into: &processor) { outcome, _ in
            #expect(outcome == .accepted)
        }
        #expect(processor.state.activeAssociations == 0)
        #expect(processor.ioAssociationState(forSource: UUID16(parsing: Self.releasedSource)!).hasAssociations == false)
    }

    @Test("one deadvertise releases every association its source owns")
    func deadvertiseReleasesMultipleAssociations() throws {
        let owner = "00000000-0000-4000-8000-0000000000e1"
        let firstObject = "00000000-0000-4000-8000-0000000000e2"
        let secondObject = "00000000-0000-4000-8000-0000000000e3"
        var processor = ProtocolProcessor<3>()
        advertiseLocalEndpoint(Self.releasedActor, into: &processor)

        // One source may advertise several identities; each can be an
        // association endpoint.
        for object in [firstObject, secondObject] {
            try withBorrowedFrame(
                topic: "coaty/3/test/ADV:CoatyObject/\(owner)",
                payload: Self.advertises(object)
            ) { frame in
                var sink = InlineProtocolActionSink<4>()
                #expect(processor.processInbound(.profile(frame), nowMS: 1, sink: &sink) == .accepted)
            }
        }
        try Self.associate(firstObject, Self.releasedActor, into: &processor)
        try Self.associate(secondObject, Self.releasedActor, into: &processor)
        #expect(processor.state.activeAssociations == 2)

        try withBorrowedFrame(
            topic: "coaty/3/test/DAD/\(owner)",
            payload: "{\"objectIds\":[\"\(firstObject)\",\"\(secondObject)\"]}"
        ) { frame in
            var sink = InlineProtocolActionSink<8>()
            let outcome = processor.processInbound(.profile(frame), nowMS: 2, sink: &sink)
            #expect(outcome == .accepted)
            #expect(sink.count == 3)
            for index in 1..<sink.count {
                guard case .associationChanged(let transition) = sink[index] else {
                    Issue.record("action \(index) was not a released association")
                    return
                }
                #expect(transition.change == .removed)
            }
        }
        #expect(processor.state.activeObjects == 1)
        #expect(processor.state.activeAssociations == 0)

        // Both released slots are reusable.
        try Self.associate(Self.freshSource, Self.releasedActor, into: &processor) { outcome in
            #expect(outcome == .accepted)
        }
        #expect(processor.state.activeAssociations == 1)
    }

    @Test("another peer cannot release a live peer's associations")
    func unrelatedDeadvertiseKeepsAssociations() throws {
        var processor = ProtocolProcessor<2>()
        advertiseLocalEndpoint(Self.liveActor, into: &processor)
        try Self.advertise(Self.liveSource, into: &processor)
        try Self.associate(Self.liveSource, Self.liveActor, into: &processor)

        // The sender does not own the named object, so neither the object nor
        // its association is removed.
        try Self.deadvertise(Self.liveSource, from: Self.freshSource, into: &processor) { outcome, _ in
            #expect(outcome == .accepted)
        }
        #expect(processor.state.activeObjects == 2)
        #expect(processor.state.activeAssociations == 1)
        #expect(processor.ioAssociationState(forSource: UUID16(parsing: Self.liveSource)!).hasAssociations == true)
    }

    @Test("an external association is deactivated before the release is reported")
    func deadvertiseReleaseOrderForExternalRoute() throws {
        let externalRoute = "external/io-a"
        var processor = ProtocolProcessor<2>()
        advertiseLocalEndpoint(Self.releasedActor, into: &processor)
        try Self.advertise(Self.releasedSource, into: &processor)

        try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(Self.releasedSource)",
            payload: """
            {"ioSourceId":"\(Self.releasedSource)","ioActorId":"\(Self.releasedActor)","associatingRoute":"\(externalRoute)"}
            """
        ) { frame in
            var sink = InlineProtocolActionSink<4>()
            #expect(processor.processInbound(
                .profile(frame),
                nowMS: 2,
                classifier: MultiExternalRouteClassifier(),
                sink: &sink
            ) == .accepted)
        }

        try Self.deadvertise(Self.releasedSource, from: Self.releasedSource, into: &processor) { outcome, sink in
            #expect(outcome == .accepted)
            #expect(sink.count == 3)
            guard case .externalRouteDeactivated(let deactivated) = sink[1] else {
                Issue.record("external route was not deactivated before release")
                return
            }
            #expect(deactivated.sourceID == UUID16(parsing: Self.releasedSource))
            #expect(deactivated.route.owned() == Array(externalRoute.utf8))
            guard case .associationChanged(let transition) = sink[2] else {
                Issue.record("released external association was not reported")
                return
            }
            #expect(transition.change == .removed)
            #expect(transition.route?.owned() == Array(externalRoute.utf8))
            #expect(transition.routeClassification == .external)
        }
    }

    private static func advertiseLocal(
        _ id: String, coreType: String, into processor: inout ProtocolProcessor<3>
    ) {
        try! withBorrowedBytes(advertises(id, coreType: coreType)) { bytes in
            var sink = InlineProtocolActionSink<2>()
            let operation = ProtocolLocalOperation.advertise(sourceID: UUID16(parsing: id)!, payload: bytes)
            #expect(processor.processOutbound(operation, sink: &sink) == .accepted)
        }
    }

    private static func associateExternal(_ actor: String, into processor: inout ProtocolProcessor<3>) {
        try! withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(liveSource)",
            payload: """
            {"ioSourceId":"\(liveSource)","ioActorId":"\(actor)","associatingRoute":"external/io-a"}
            """
        ) { frame in
            var sink = InlineProtocolActionSink<2>()
            #expect(processor.processInbound(
                .profile(frame), nowMS: 2, classifier: MultiExternalRouteClassifier(), sink: &sink
            ) == .accepted)
            #expect(sink.count == (actor == liveActor ? 2 : 1))
        }
    }

    @Test("removing a peer actor keeps the local actor's external subscription")
    func peerActorWithdrawalKeepsLocalSubscription() throws {
        var processor = ProtocolProcessor<3>()
        Self.advertiseLocal(Self.liveSource, coreType: "IoSource", into: &processor)
        Self.advertiseLocal(Self.liveActor, coreType: "IoActor", into: &processor)
        try withBorrowedFrame(
            topic: "coaty/3/test/ADV:CoatyObject/\(Self.releasedActor)",
            payload: Self.advertises(Self.releasedActor, coreType: "IoActor")
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            #expect(processor.processInbound(.profile(frame), nowMS: 1, sink: &sink) == .accepted)
        }
        Self.associateExternal(Self.liveActor, into: &processor)
        Self.associateExternal(Self.releasedActor, into: &processor)
        try withBorrowedFrame(
            topic: "coaty/3/test/DAD/\(Self.releasedActor)",
            payload: "{\"objectIds\":[\"\(Self.releasedActor)\"]}"
        ) { frame in
            var sink = InlineProtocolActionSink<2>()
            #expect(processor.processInbound(.profile(frame), nowMS: 3, sink: &sink) == .accepted)
            #expect(sink.count == 2)
            guard case .deliver = sink[0], case .associationChanged(let transition) = sink[1] else {
                Issue.record("expected delivery and peer release only")
                return
            }
            #expect(transition.change == .removed)
            #expect(transition.actorID == UUID16(parsing: Self.releasedActor))
            #expect(transition.route?.owned() == Array("external/io-a".utf8))
            #expect(transition.routeClassification == .external)
        }
        #expect(processor.state.activeAssociations == 1)
        #expect(processor.ioAssociationState(forActor: UUID16(parsing: Self.liveActor)!).hasAssociations)
    }

    @Test("local withdrawal publishes then deactivates and releases exactly once", arguments: [false, true])
    func localDeadvertiseRelease(loopback: Bool) {
        var processor = ProtocolProcessor<3>()
        Self.advertiseLocal(Self.liveActor, coreType: "IoActor", into: &processor)
        Self.associateExternal(Self.liveActor, into: &processor)
        let before = processor.state
        let actor = UUID16(parsing: Self.liveActor)!
        try! withBorrowedFrame(
            topic: "coaty/3/test/DAD/\(Self.liveActor)",
            payload: "{\"objectIds\":[\"\(Self.liveActor)\"]}"
        ) { frame in
            let operation = ProtocolLocalOperation.deadvertise(sourceID: actor, payload: frame.payload)
            var small = InlineProtocolActionSink<2>()
            #expect(processor.processOutbound(operation, sink: &small) == .rejected(.capacityExceeded))
            #expect(small.count == 0)
            #expect(processor.state == before)
            var sink = InlineProtocolActionSink<3>()
            #expect(processor.processOutbound(operation, sink: &sink) == .accepted)
            #expect(sink.count == 3)
            guard case .publish(let publication) = sink[0],
                  case .externalRouteDeactivated(let route) = sink[1],
                  case .associationChanged(let release) = sink[2] else {
                Issue.record("expected publication, deactivation, then release")
                return
            }
            #expect(route.actorID == actor)
            #expect(route.route.owned() == Array("external/io-a".utf8))
            #expect(release.change == .removed)
            #expect(release.actorID == actor)
            #expect(release.delivery.routingKey == publication.routingKey)
            #expect(release.delivery.topic == nil)
            #expect(release.delivery.payload.ownedBytes() == publication.payload.ownedBytes())
            if loopback {
                sink.removeAll()
                #expect(processor.processInbound(.profile(frame), nowMS: 4, sink: &sink) == .accepted)
                #expect(sink.count == 1)
                guard case .deliver = sink[0] else { Issue.record("expected delivery only"); return }
            }
        }
        #expect(processor.state.activeObjects == 0)
        #expect(processor.state.activeAssociations == 0)
    }

    @Test("a duplicate ID keeps the row until the last owner withdraws", arguments: [false, true])
    func deadvertiseWithSurvivingOwner(localFirst: Bool) {
        var processor = ProtocolProcessor<3>()
        Self.advertiseLocal(Self.liveSource, coreType: "IoSource", into: &processor)
        Self.advertiseLocal(Self.liveActor, coreType: "IoActor", into: &processor)
        Self.associateExternal(Self.liveActor, into: &processor)
        try! withBorrowedFrame(
            topic: "coaty/3/test/ADV:CoatyObject/\(Self.freshSource)",
            payload: Self.advertises(Self.liveSource)
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            #expect(processor.processInbound(.profile(frame), nowMS: 3, sink: &sink) == .accepted)
        }
        #expect(processor.state.activeObjects == 3)
        for local in [localFirst, !localFirst] {
            let owner = local ? Self.liveSource : Self.freshSource
            try! withBorrowedFrame(
                topic: "coaty/3/test/DAD/\(owner)",
                payload: "{\"objectIds\":[\"\(Self.liveSource)\"]}"
            ) { frame in
                var sink = InlineProtocolActionSink<3>()
                let outcome = local
                    ? processor.processOutbound(.deadvertise(sourceID: UUID16(parsing: owner)!, payload: frame.payload), sink: &sink)
                    : processor.processInbound(.profile(frame), nowMS: 4, sink: &sink)
                #expect(outcome == .accepted)
                #expect(sink.count == (local == localFirst ? 1 : 3))
            }
            #expect(processor.state.activeObjects == (local == localFirst ? 2 : 1))
            #expect(processor.state.activeAssociations == (local == localFirst ? 1 : 0))
        }
    }

    @Test("a surviving peer actor keeps the row but cannot hold a local subscription")
    func localActorWithdrawalWithPeerOwner() {
        var processor = ProtocolProcessor<3>()
        Self.advertiseLocal(Self.liveSource, coreType: "IoSource", into: &processor)
        Self.advertiseLocal(Self.liveActor, coreType: "IoActor", into: &processor)
        Self.associateExternal(Self.liveActor, into: &processor)
        try! withBorrowedFrame(
            topic: "coaty/3/test/ADV:IoActor/\(Self.freshSource)",
            payload: Self.advertises(Self.liveActor, coreType: "IoActor")
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            #expect(processor.processInbound(.profile(frame), nowMS: 3, sink: &sink) == .accepted)
        }
        try! withBorrowedFrame(
            topic: "coaty/3/test/DAD/\(Self.freshSource)",
            payload: "{\"objectIds\":[\"\(Self.liveActor)\"]}"
        ) { frame in
            let local = ProtocolLocalOperation.deadvertise(sourceID: UUID16(parsing: Self.liveActor)!, payload: frame.payload)
            var sink = InlineProtocolActionSink<2>()
            #expect(processor.processOutbound(local, sink: &sink) == .accepted)
            #expect(processor.state.activeAssociations == 1)
            guard case .publish = sink[0], case .externalRouteDeactivated = sink[1] else {
                Issue.record("expected withdrawal and transport cleanup only")
                return
            }
            sink.removeAll()
            #expect(processor.processInbound(.profile(frame), nowMS: 4, sink: &sink) == .accepted)
            #expect(processor.state.activeAssociations == 0)
            guard case .deliver = sink[0], case .associationChanged(let release) = sink[1] else {
                Issue.record("expected final removal without a second deactivation")
                return
            }
            #expect(release.change == .removed)
        }
    }

    @Test("a sink that cannot hold the release leaves state unchanged")
    func deadvertiseReleaseRejectsWithoutMutation() throws {
        var processor = ProtocolProcessor<2>()
        advertiseLocalEndpoint(Self.releasedActor, into: &processor)
        try Self.advertise(Self.releasedSource, into: &processor)
        try Self.associate(Self.releasedSource, Self.releasedActor, into: &processor)

        // The Deadvertise delivery plus the release report need two slots.
        try withBorrowedFrame(
            topic: "coaty/3/test/DAD/\(Self.releasedSource)",
            payload: "{\"objectIds\":[\"\(Self.releasedSource)\"]}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            let outcome = processor.processInbound(.profile(frame), nowMS: 3, sink: &sink)
            #expect(outcome == .rejected(.capacityExceeded))
            #expect(sink.count == 0)
        }
        #expect(processor.state.activeObjects == 2)
        #expect(processor.state.activeAssociations == 1)
    }
}
