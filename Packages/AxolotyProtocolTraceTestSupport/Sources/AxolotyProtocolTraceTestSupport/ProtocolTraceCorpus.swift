// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Foundation

/// Versioned deterministic traces for the G2 protocol seam.
enum ProtocolTraceCorpus {
    static let eventFamilies = Set(TraceEventFamily.allCases)

    static func load() throws -> [ProtocolTrace] {
        let seeds = try loadFixtureSeeds()
        var traces = try TraceEventFamily.allCases.flatMap { family in
            let seed = try fixtureSeed(for: family, in: seeds)
            return [positiveTrace(for: family, seed: seed), malformedTrace(for: family, seed: seed)]
        }
        let associateSeed = try fixtureSeed(for: .associate, in: seeds)
        traces.append(contentsOf: [
            saturationTrace(seed: try fixtureSeed(for: .advertise, in: seeds)),
            duplicateTrace(seed: try fixtureSeed(for: .advertise, in: seeds)),
            staleCorrelationTrace(seed: try fixtureSeed(for: .return, in: seeds)),
            unsupportedTrace(seed: try fixtureSeed(for: .channel, in: seeds)),
            deadlineTrace(seed: try fixtureSeed(for: .discover, in: seeds)),
            payloadLimitTrace(seed: try fixtureSeed(for: .channel, in: seeds)),
            externalRouteTrace(seed: associateSeed),
            incompatibleExternalRouteTrace(seed: associateSeed),
        ])
        let lifecycleSeed = try fixtureSeed(for: .advertise, in: seeds)
        traces.append(multiStepDuplicateTrace(seed: lifecycleSeed))
        return traces
    }

    private struct FixtureSeedFile: Decodable {
        let schemaVersion: Int
        let families: [FixtureSeed]
    }

    private struct FixtureSeed: Decodable {
        let family: TraceEventFamily
        let valid: String
        let malformed: String
        let externalRoute: String
    }

    private enum CorpusError: Error {
        case missingFixture
        case invalidFixtureSchema
    }

    private static func loadFixtureSeeds() throws -> [TraceEventFamily: FixtureSeed] {
        guard let url = Bundle.module.url(forResource: "family-seeds", withExtension: "json") else {
            throw CorpusError.missingFixture
        }
        let document = try JSONDecoder().decode(FixtureSeedFile.self, from: Data(contentsOf: url))
        guard document.schemaVersion == 1, document.families.count == TraceEventFamily.allCases.count else {
            throw CorpusError.invalidFixtureSchema
        }
        return Dictionary(uniqueKeysWithValues: document.families.map { ($0.family, $0) })
    }

    private static func fixtureSeed(
        for family: TraceEventFamily,
        in seeds: [TraceEventFamily: FixtureSeed]
    ) throws -> FixtureSeed {
        guard let seed = seeds[family] else { throw CorpusError.missingFixture }
        return seed
    }

    private static func fixtureID(_ family: TraceEventFamily, _ variant: String) -> String {
        "protocol-trace/family-seeds.json#\(family.rawValue).\(variant)"
    }

    private static func positiveTrace(for family: TraceEventFamily, seed: FixtureSeed) -> ProtocolTrace {
        if family == .ioValue {
            return ioValueTrace(id: "positive-IOV", fixture: fixtureID(family, "valid"), payload: seed.valid)
        }
        let (direction, operation, objectID, correlationID, route, priorState, nextState) = positiveShape(for: family)
        let fixtureVariant = family == .associate ? "externalRoute" : "valid"
        let input = TraceInput(
            family: family,
            direction: direction,
            fixtureID: fixtureID(family, fixtureVariant),
            fixturePayload: family == .associate ? seed.externalRoute : seed.valid,
            objectID: objectID,
            correlationID: correlationID,
            associatingRoute: route,
            routeClassification: family == .associate ? .external : nil,
            // The pinned CoatyJS external fixture omits the optional wire flag;
            // binding classification is carried separately above.
            isExternalRoute: nil
        )
        let step = TraceStep(
            sequence: 1,
            timeMilliseconds: 100,
            priorState: priorState,
            capabilities: TraceCapabilities(),
            limits: .default,
            input: input,
            localOperation: operation,
            expected: TraceObservation(
                actions: [TraceAction(
                    kind: operation == .publishOutbound ? "publish" : "deliver",
                    family: family,
                    correlationID: correlationID,
                    route: expectedRoute(for: input),
                    payload: Array((family == .associate ? seed.externalRoute : seed.valid).utf8)
                )],
                rejection: nil,
                nextState: nextState
            )
        )
        return ProtocolTrace(
            id: "positive-\(family.rawValue)",
            description: "Accepted \(family.rawValue) trace loaded from the maintained fixture seed",
            initialState: priorState,
            steps: [step]
        )
    }

    /// Seed the local actor and its association so a positive value trace exercises delivery.
    static func ioValueTrace(id: String, fixture: String, payload: String) -> ProtocolTrace {
        // Replay maps object-001 and trace-source to these deterministic UUIDs.
        let actor = "c019ba64-0000-4000-8000-000000000001"
        let source = "a411ffc4-0000-4000-8000-000000000001"
        let route = "coaty/3/trace/IOV/\(source)"
        let advertise = #"{"object":{"objectId":"\#(actor)","coreType":"IoActor","objectType":"coaty.IoActor","name":"actor"}}"#
        let associate = #"{"ioSourceId":"\#(source)","ioActorId":"\#(actor)","associatingRoute":"\#(route)"}"#
        let advertised = TraceState(activeObjectIDs: ["object-001"], generation: 1)
        let associated = TraceState(activeObjectIDs: ["object-001"], associationIDs: ["trace-source"], generation: 2)
        let delivered = TraceState(activeObjectIDs: ["object-001"], associationIDs: ["trace-source"], generation: 3)

        func step(_ sequence: Int, _ input: TraceInput, from prior: TraceState, to next: TraceState) -> TraceStep {
            let outbound = input.direction == .outbound
            let action = TraceAction(
                kind: outbound ? "publish" : "deliver", family: input.family,
                route: "profile", payload: Array(input.fixturePayload.utf8)
            )
            return TraceStep(
                sequence: sequence, timeMilliseconds: UInt64(sequence), priorState: prior,
                capabilities: TraceCapabilities(), limits: .default, input: input,
                localOperation: outbound ? .publishOutbound : .processInbound,
                expected: TraceObservation(actions: [action], rejection: nil, nextState: next)
            )
        }

        let local = TraceInput(family: .advertise, direction: .outbound, fixtureID: "\(fixture)-actor",
                               fixturePayload: advertise, objectID: "object-001")
        let pair = TraceInput(family: .associate, direction: .inbound, fixtureID: "\(fixture)-association",
                              fixturePayload: associate, objectID: "trace-source", associatingRoute: route, routeClassification: .coaty)
        let value = TraceInput(family: .ioValue, direction: .inbound, fixtureID: fixture, fixturePayload: payload)
        return ProtocolTrace(
            id: id, description: "Associated profile IoValue", initialState: TraceState(),
            setup: [step(1, local, from: TraceState(), to: advertised), step(2, pair, from: advertised, to: associated)],
            steps: [step(3, value, from: associated, to: delivered)]
        )
    }

    private static func expectedRoute(for input: TraceInput) -> String {
        input.routeClassification == .external ? "external" : "profile"
    }

    private static func malformedTrace(for family: TraceEventFamily, seed: FixtureSeed) -> ProtocolTrace {
        let state = TraceState()
        let input = TraceInput(
            family: family,
            direction: .inbound,
            fixtureID: fixtureID(family, "malformed"),
            fixturePayload: seed.malformed
        )
        let step = TraceStep(
            sequence: 1,
            timeMilliseconds: 100,
            priorState: state,
            capabilities: TraceCapabilities(),
            limits: .default,
            input: input,
            localOperation: .processInbound,
            expected: TraceObservation(
                actions: [],
                rejection: TraceRejection(code: .malformed, reason: "fixture is marked malformed"),
                nextState: state
            )
        )
        return ProtocolTrace(
            id: "malformed-\(family.rawValue)",
            description: "Malformed \(family.rawValue) fixture is rejected without state mutation",
            initialState: state,
            steps: [step]
        )
    }

    private static func positiveShape(
        for family: TraceEventFamily
    ) -> (
        TraceDirection,
        TraceLocalOperation,
        String?,
        String?,
        String?,
        TraceState,
        TraceState
    ) {
        switch family {
        case .advertise:
            return (.inbound, .processInbound, "object-001", nil, nil, TraceState(), TraceState(activeObjectIDs: ["object-001"], generation: 1))
        case .deadvertise:
            return (.inbound, .processInbound, "object-001", nil, nil, TraceState(activeObjectIDs: ["object-001"], generation: 1), TraceState(generation: 2))
        case .associate:
            return (.inbound, .processInbound, "route-001", nil, "external/wire-compat-v1/io-external-1", TraceState(), TraceState(generation: 1))
        case .discover, .query, .update, .call:
            return (.outbound, .publishOutbound, nil, "correlation-001", nil, TraceState(), TraceState(pendingCorrelationIDs: ["correlation-001"], generation: 1))
        case .resolve, .retrieve, .complete, .return:
            return (.inbound, .processInbound, nil, "correlation-001", nil, TraceState(pendingCorrelationIDs: ["correlation-001"], generation: 1), TraceState(pendingCorrelationIDs: ["correlation-001"], generation: 2))
        case .channel, .ioValue:
            return (.inbound, .processInbound, nil, nil, nil, TraceState(), TraceState(generation: 1))
        }
    }

    // Only local registrations still reject both duplicates and saturation
    // across profiles. Seed ownership through the production publish path.
    private static func saturationTrace(seed: FixtureSeed) -> ProtocolTrace {
        let first = localAdvertise(seed: seed, limits: TraceLimits(
            maximumPayloadBytes: 512, maximumObjects: 1, maximumPendingCorrelations: 4
        ))
        let full = first.expected.nextState
        let second = TraceStep(
            sequence: 2,
            timeMilliseconds: 200,
            priorState: full,
            capabilities: first.capabilities,
            limits: first.limits,
            input: TraceInput(
                family: .advertise,
                direction: .outbound,
                fixtureID: fixtureID(.advertise, "valid+second-object"),
                fixturePayload: #"{"object":{"coreType":"CoatyObject","objectId":"c319bf1d-0000-4000-8000-000000000001"}}"#,
                objectID: "object-002"
            ),
            localOperation: .publishOutbound,
            expected: rejected(.saturated, "object table is at capacity", state: full)
        )
        return ProtocolTrace(
            id: "negative-saturation",
            description: "A full local object table rejects a new local registration atomically",
            initialState: TraceState(),
            setup: [first],
            steps: [second]
        )
    }

    private static func duplicateTrace(seed: FixtureSeed) -> ProtocolTrace {
        let first = localAdvertise(seed: seed)
        return ProtocolTrace(
            id: "negative-duplicate",
            description: "A duplicate local registration is rejected",
            initialState: TraceState(),
            setup: [first],
            steps: [duplicateLocalAdvertise(after: first)]
        )
    }

    private static func staleCorrelationTrace(seed: FixtureSeed) -> ProtocolTrace {
        let state = TraceState()
        let input = TraceInput(
            family: .return,
            direction: .inbound,
            fixtureID: fixtureID(.return, "valid"),
            fixturePayload: seed.valid,
            correlationID: "stale-correlation"
        )
        return singleStep(
            id: "negative-stale-correlation",
            description: "A stale response token cannot mutate state",
            state: state,
            input: input,
            expected: rejected(.correlationMismatch, "response correlation is not pending", state: state)
        )
    }

    private static func unsupportedTrace(seed: FixtureSeed) -> ProtocolTrace {
        let state = TraceState()
        let input = TraceInput(
            family: .channel,
            direction: .inbound,
            fixtureID: fixtureID(.channel, "valid"),
            fixturePayload: seed.valid
        )
        let capabilities = TraceCapabilities(supportedFamilies: TraceEventFamily.allCases.filter { $0 != .channel })
        return singleStep(
            id: "negative-unsupported",
            description: "An unsupported family is rejected explicitly",
            state: state,
            input: input,
            capabilities: capabilities,
            expected: rejected(.unsupported, "family is outside the runtime capability set", state: state)
        )
    }

    private static func deadlineTrace(seed: FixtureSeed) -> ProtocolTrace {
        let state = TraceState()
        let input = TraceInput(
            family: .discover,
            direction: .outbound,
            fixtureID: fixtureID(.discover, "valid"),
            fixturePayload: seed.valid,
            correlationID: "expired-correlation",
            deadlineExpired: true
        )
        return singleStep(
            id: "negative-deadline",
            description: "A deadline rejection does not retain a pending request",
            state: state,
            timeMilliseconds: 5_000,
            input: input,
            operation: .publishOutbound,
            expected: rejected(.deadlineExpired, "operation deadline has elapsed", state: state)
        )
    }

    private static func payloadLimitTrace(seed: FixtureSeed) -> ProtocolTrace {
        let state = TraceState()
        let input = TraceInput(
            family: .channel,
            direction: .inbound,
            fixtureID: fixtureID(.channel, "valid+padding-2049"),
            fixturePayload: seed.valid + String(repeating: " ", count: 2_049)
        )
        return singleStep(
            id: "negative-payload-limit",
            description: "Payload limit is distinct from state capacity",
            state: state,
            input: input,
            expected: rejected(.payloadTooLarge, "payload exceeds bounded trace workspace", state: state)
        )
    }

    private static func externalRouteTrace(seed: FixtureSeed) -> ProtocolTrace {
        let state = TraceState()
        let input = TraceInput(
            family: .associate,
            direction: .inbound,
            fixtureID: fixtureID(.associate, "externalRoute"),
            fixturePayload: seed.externalRoute,
            objectID: "external-route-001",
            associatingRoute: "external/wire-compat-v1/io-external-1",
            routeClassification: .external,
            isExternalRoute: nil
        )
        return singleStep(
            id: "positive-external-route",
            description: "Typed Coaty IO association accepts a binding-classified external route",
            state: state,
            input: input,
            expected: TraceObservation(
                actions: [TraceAction(
                    kind: "deliver",
                    family: .associate,
                    route: "external",
                    payload: Array(seed.externalRoute.utf8)
                )],
                rejection: nil,
                nextState: TraceState(generation: 1)
            )
        )
    }

    private static func incompatibleExternalRouteTrace(seed: FixtureSeed) -> ProtocolTrace {
        let state = TraceState()
        // Use a Coaty route so the binding classifies it as Coaty. If this
        // fixture kept an external route with `isExternalRoute: true`, both
        // values would agree and the protocol would accept the association.
        let profileRoute = "coaty/3/trace/IOV/00000000-0000-4000-8000-000000000001"
        let coatyAssociation = seed.externalRoute.replacingOccurrences(
            of: "external/wire-compat-v1/io-external-1",
            with: profileRoute
        )
        let input = TraceInput(
            family: .associate,
            direction: .inbound,
            fixtureID: fixtureID(.associate, "externalRoute"),
            fixturePayload: String(coatyAssociation.dropLast()) + ",\"isExternalRoute\":true}",
            objectID: "invalid-route-001",
            associatingRoute: profileRoute,
            routeClassification: .coaty,
            isExternalRoute: true
        )
        return singleStep(
            id: "negative-external-route",
            description: "An external-route flag cannot contradict binding classification",
            state: state,
            input: input,
            expected: rejected(.externalRouteMismatch, "external route flag does not match the binding route", state: state)
        )
    }

    private static func multiStepDuplicateTrace(seed: FixtureSeed) -> ProtocolTrace {
        let first = localAdvertise(seed: seed)
        return ProtocolTrace(
            id: "multi-step-duplicate",
            description: "A duplicate local Advertise is rejected after a prior accepted transition",
            initialState: TraceState(),
            steps: [first, duplicateLocalAdvertise(after: first)]
        )
    }

    private static func localAdvertise(seed: FixtureSeed, limits: TraceLimits = .default) -> TraceStep {
        let payload = seed.valid.replacingOccurrences(of: #""objectId""#, with: #""coreType":"CoatyObject","objectId""#)
        return TraceStep(
            sequence: 1,
            timeMilliseconds: 100,
            priorState: TraceState(),
            capabilities: TraceCapabilities(),
            limits: limits,
            input: TraceInput(
                family: .advertise,
                direction: .outbound,
                fixtureID: fixtureID(.advertise, "valid+core-type"),
                fixturePayload: payload,
                objectID: "object-001"
            ),
            localOperation: .publishOutbound,
            expected: TraceObservation(
                actions: [TraceAction(
                    kind: "publish",
                    family: .advertise,
                    route: "profile",
                    payload: Array(payload.utf8)
                )],
                rejection: nil,
                nextState: TraceState(activeObjectIDs: ["object-001"], generation: 1)
            )
        )
    }

    private static func duplicateLocalAdvertise(after first: TraceStep) -> TraceStep {
        TraceStep(
            sequence: 2,
            timeMilliseconds: 200,
            priorState: first.expected.nextState,
            capabilities: first.capabilities,
            limits: first.limits,
            input: TraceInput(
                family: .advertise,
                direction: .outbound,
                fixtureID: fixtureID(.advertise, "valid+core-type"),
                fixturePayload: first.input.fixturePayload,
                objectID: "object-001",
                duplicate: true
            ),
            localOperation: .publishOutbound,
            expected: TraceObservation(
                actions: [],
                rejection: TraceRejection(code: .duplicate, reason: "object is already active"),
                nextState: first.expected.nextState
            )
        )
    }

    private static func singleStep(
        id: String,
        description: String,
        state: TraceState,
        timeMilliseconds: UInt64 = 100,
        input: TraceInput,
        limits: TraceLimits = .default,
        capabilities: TraceCapabilities = TraceCapabilities(),
        operation: TraceLocalOperation = .processInbound,
        expected: TraceObservation
    ) -> ProtocolTrace {
        ProtocolTrace(
            id: id,
            description: description,
            initialState: state,
            steps: [TraceStep(
                sequence: 1,
                timeMilliseconds: timeMilliseconds,
                priorState: state,
                capabilities: capabilities,
                limits: limits,
                input: input,
                localOperation: operation,
                expected: expected
            )]
        )
    }

    private static func rejected(_ code: TraceRejectionCode, _ reason: String, state: TraceState) -> TraceObservation {
        TraceObservation(actions: [], rejection: TraceRejection(code: code, reason: reason), nextState: state)
    }
}
