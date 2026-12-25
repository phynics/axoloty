// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
import AxolotyWire

/// One Associate payload. A frame without a route ends the association.
struct AssociateSample: Sendable {
    static let localSource = "00000000-0000-4000-8000-0000000000d1"
    static let localActor = "00000000-0000-4000-8000-0000000000d2"
    static let peerSource = "00000000-0000-4000-8000-0000000000e1"
    static let peerActor = "00000000-0000-4000-8000-0000000000e2"

    var source = Self.peerSource
    var actor = Self.localActor
    var route: String?
    var rate: Int?

    var payload: String {
        let routeField = route.map { #","associatingRoute":"\#($0)""# } ?? ""
        let rateField = rate.map { #","updateRate":\#($0)"# } ?? ""
        return #"{"ioSourceId":"\#(source)","ioActorId":"\#(actor)"\#(routeField)\#(rateField)}"#
    }
}

/// An Associate, the ones accepted before it, and the ordered actions it causes.
struct AssociateEffectCase: Sendable, CustomTestStringConvertible {
    let testDescription: String
    var earlier: [AssociateSample] = []
    let sample: AssociateSample
    let actions: [String]
}

extension ProtocolProcessorTests {
    static let associateEffectCases: [AssociateEffectCase] = [
        AssociateEffectCase(
            testDescription: "establish external",
            sample: AssociateSample(route: "external/io-a"),
            actions: ["established external/io-a", "activate external/io-a"]
        ),
        AssociateEffectCase(
            testDescription: "establish coaty",
            sample: AssociateSample(route: "coaty/io-c"),
            actions: ["established coaty/io-c"]
        ),
        AssociateEffectCase(
            testDescription: "establish coaty in the row of a removed external association",
            earlier: [AssociateSample(route: "external/io-a"), AssociateSample()],
            sample: AssociateSample(route: "coaty/io-c"),
            actions: ["established coaty/io-c"]
        ),
        AssociateEffectCase(
            testDescription: "establish external for a peer actor",
            sample: AssociateSample(
                source: AssociateSample.localSource, actor: AssociateSample.peerActor, route: "external/io-a"
            ),
            actions: ["established external/io-a"]
        ),
        AssociateEffectCase(
            testDescription: "replace external route",
            earlier: [AssociateSample(route: "external/io-a")],
            sample: AssociateSample(route: "external/io-b"),
            actions: ["deactivate external/io-a", "updated external/io-b", "activate external/io-b"]
        ),
        AssociateEffectCase(
            testDescription: "change kind to coaty",
            earlier: [AssociateSample(route: "external/io-a")],
            sample: AssociateSample(route: "coaty/io-c"),
            actions: ["deactivate external/io-a", "updated coaty/io-c"]
        ),
        AssociateEffectCase(
            testDescription: "change kind to external",
            earlier: [AssociateSample(route: "coaty/io-c")],
            sample: AssociateSample(route: "external/io-a"),
            actions: ["updated external/io-a", "activate external/io-a"]
        ),
        AssociateEffectCase(
            testDescription: "change rate only",
            earlier: [AssociateSample(route: "external/io-a", rate: 500)],
            sample: AssociateSample(route: "external/io-a", rate: 750),
            actions: ["updated external/io-a"]
        ),
        AssociateEffectCase(
            testDescription: "remove external",
            earlier: [AssociateSample(route: "external/io-a")],
            sample: AssociateSample(),
            actions: ["deactivate external/io-a", "removed external/io-a"]
        ),
        AssociateEffectCase(
            testDescription: "remove coaty",
            earlier: [AssociateSample(route: "coaty/io-c")],
            sample: AssociateSample(),
            actions: ["removed coaty/io-c"]
        ),
        AssociateEffectCase(
            testDescription: "foreign pair",
            sample: AssociateSample(actor: AssociateSample.peerActor, route: "external/io-a"),
            actions: ["deliver"]
        ),
    ]

    @Test("an Associate reserves exactly the actions it appends", arguments: associateEffectCases)
    func associateReservesExactActionCount(_ testCase: AssociateEffectCase) throws {
        var processor = ProtocolProcessor<2>()
        advertiseLocalEndpoint(AssociateSample.localSource, coreType: "IoSource", into: &processor)
        advertiseLocalEndpoint(AssociateSample.localActor, into: &processor)
        for sample in testCase.earlier {
            let accepted = try Self.receive(sample, sinkCapacity: 3, by: &processor)
            #expect(accepted.outcome == .accepted)
        }
        let before = processor.state
        let required = testCase.actions.count

        let rejected = try Self.receive(testCase.sample, sinkCapacity: required - 1, by: &processor)
        #expect(rejected.outcome == .rejected(.capacityExceeded))
        #expect(rejected.rejectedActionCount == required)
        #expect(rejected.actions.isEmpty)
        #expect(processor.state == before)

        // The same actions as without the rejection show that no row changed.
        let accepted = try Self.receive(testCase.sample, sinkCapacity: required, by: &processor)
        #expect(accepted.outcome == .accepted)
        #expect(accepted.actions == testCase.actions)
        #expect(processor.state.generation == before.generation + 1)
    }

    @Test("a local Associate has the effects of a peer Associate, and its echo has none", arguments: associateEffectCases)
    func localAssociateHasPeerEffects(_ testCase: AssociateEffectCase) throws {
        var processor = ProtocolProcessor<2>()
        advertiseLocalEndpoint(AssociateSample.localSource, coreType: "IoSource", into: &processor)
        advertiseLocalEndpoint(AssociateSample.localActor, into: &processor)
        for sample in testCase.earlier {
            let accepted = try Self.receive(sample, sinkCapacity: 3, by: &processor)
            #expect(accepted.outcome == .accepted)
        }
        let before = processor.state
        let isForeign = testCase.actions == ["deliver"]
        let expected = ["publish"] + (isForeign ? [] : testCase.actions)

        let rejected = try Self.publish(testCase.sample, sinkCapacity: expected.count - 1, by: &processor)
        #expect(rejected.outcome == .rejected(.capacityExceeded))
        #expect(rejected.rejectedActionCount == expected.count)
        #expect(rejected.actions.isEmpty)
        #expect(processor.state == before)

        let accepted = try Self.publish(testCase.sample, sinkCapacity: expected.count, by: &processor)
        #expect(accepted.outcome == .accepted)
        #expect(accepted.actions == expected)
        let after = processor.state
        #expect(after.generation == before.generation + 1)

        guard !isForeign else { return }
        let echo = try Self.receive(testCase.sample, sinkCapacity: 3, by: &processor)
        #expect(echo.outcome == .ignored)
        #expect(echo.actions.isEmpty)
        #expect(processor.state == after)
    }

    @Test("a local Associate activates its external route once, and its removal deactivates it once")
    func localAssociateActivatesExternalRouteOnce() throws {
        var processor = ProtocolProcessor<2>()
        advertiseLocalEndpoint(AssociateSample.localActor, into: &processor)
        let establish = AssociateSample(route: "external/io-a")
        let remove = AssociateSample()

        let established = try Self.publish(establish, sinkCapacity: 4, by: &processor)
        #expect(established.actions == ["publish", "established external/io-a", "activate external/io-a"])
        #expect(try Self.publish(establish, sinkCapacity: 4, by: &processor).outcome == .ignored)
        #expect(processor.state.activeAssociations == 1)

        let removed = try Self.publish(remove, sinkCapacity: 4, by: &processor)
        #expect(removed.actions == ["publish", "deactivate external/io-a", "removed external/io-a"])
        #expect(try Self.publish(remove, sinkCapacity: 4, by: &processor).outcome == .ignored)
        #expect(processor.state.activeAssociations == 0)
    }

    private static func publish(
        _ sample: AssociateSample,
        sinkCapacity: Int,
        by processor: inout ProtocolProcessor<2>
    ) throws -> (outcome: ProtocolProcessOutcome, actions: [String], rejectedActionCount: Int?) {
        try withBorrowedBytes(sample.payload) { payload in
            var sink = ReusableProtocolActionSink(capacity: sinkCapacity)
            let outcome = processor.processOutbound(
                .associate(sourceID: source, payload: payload, contextName: protocolSlice("test-context")),
                classifier: MultiExternalRouteClassifier(), sink: &sink
            )
            var actions: [String] = []
            for index in 0..<sink.count {
                actions.append(summary(of: sink[index], for: sample))
                guard case .associationChanged(let transition)? = sink[index] else { continue }
                // Runtimes tell a local Associate from a received one by its topic.
                #expect(transition.delivery.topic == nil)
                #expect(transition.delivery.routingKey.sourceID == source)
            }
            return (outcome, actions, sink.rejectedActionCount)
        }
    }

    private static func receive(
        _ sample: AssociateSample,
        sinkCapacity: Int,
        by processor: inout ProtocolProcessor<2>
    ) throws -> (outcome: ProtocolProcessOutcome, actions: [String], rejectedActionCount: Int?) {
        try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(sample.source)",
            payload: sample.payload
        ) { frame in
            var sink = ReusableProtocolActionSink(capacity: sinkCapacity)
            let outcome = processor.processInbound(
                .profile(frame), nowMS: 1, classifier: MultiExternalRouteClassifier(), sink: &sink
            )
            var actions: [String] = []
            for index in 0..<sink.count { actions.append(summary(of: sink[index], for: sample)) }
            return (outcome, actions, sink.rejectedActionCount)
        }
    }

    /// Checks the endpoint IDs of one action and names its kind and route.
    private static func summary(of action: BorrowedProtocolAction?, for sample: AssociateSample) -> String {
        switch action {
        case .deliver:
            return "deliver"
        case .associationChanged(let transition):
            #expect(transition.sourceID == UUID16(parsing: sample.source))
            #expect(transition.actorID == UUID16(parsing: sample.actor))
            let route = String(decoding: transition.route?.owned() ?? [], as: UTF8.self)
            let expected: ProtocolRouteClassification = route.hasPrefix("external/") ? .external : .coaty
            #expect(transition.routeClassification == expected)
            return "\(transition.change) \(route)"
        case .externalRouteActivated(let transition):
            return "activate \(route(of: transition, for: sample))"
        case .externalRouteDeactivated(let transition):
            return "deactivate \(route(of: transition, for: sample))"
        case .publish(let publication):
            #expect(publication.routingKey.capability == .associate)
            #expect(publication.isApplicationDelivery)
            return "publish"
        case nil:
            return "unexpected"
        }
    }

    private static func route(of transition: BorrowedExternalRouteTransition, for sample: AssociateSample) -> String {
        #expect(transition.sourceID == UUID16(parsing: sample.source))
        #expect(transition.actorID == UUID16(parsing: sample.actor))
        return String(decoding: transition.route.owned(), as: UTF8.self)
    }
}
