// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyIoRouting
import Axoloty
import AxolotyObjectModel
import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire
import Testing

@Test("Basic routing limits use the bounded host defaults")
func basicRoutingLimitsDefaultToBoundedCapacity() {
    let limits = IoRoutingLimits()
    #expect(limits.maximumEndpoints == 64)
    #expect(limits.maximumAssociations == 64)
}

@Test("Basic routing limits retain explicit bounded values")
func basicRoutingLimitsRetainValues() {
    let limits = IoRoutingLimits(maximumEndpoints: 4, maximumAssociations: 7)
    #expect(limits == IoRoutingLimits(maximumEndpoints: 4, maximumAssociations: 7))
}

@Test("late routing registration failure rolls back the provisional stream")
func basicRoutingLateFailureRollsBackRegistration() throws {
    let identity = try RuntimeIdentity(id: objectID("00000000-0000-4000-8000-000000000121").uuid, name: "routing-atomic")
    let capacities = try RuntimeCapacities(eventStreams: 5)
    var builder = try RuntimeBuilder(identity: identity, namespace: "routing-atomic", capacities: capacities)
    let module = RuntimeModuleRegistration(run: { _ in })
    for index in 0..<4 {
        try builder.withRuntimeModule(key: "occupied-\(index)", registration: module)
    }
    let contextJSON: StaticString = "{\"objectId\":\"00000000-0000-4000-8000-000000000122\",\"objectType\":\"coaty.IoContext\",\"name\":\"context\",\"coreType\":\"IoContext\"}"
    let context = try Object<IoContext>(decoding: ByteSlice(bytes: contextJSON.utf8Start, length: contextJSON.utf8CodeUnitCount))

    do {
        try builder.basicIoRouting(context: context)
        Issue.record("routing unexpectedly succeeded with a full module table")
    } catch {
        // The provisional stream must be discarded with the module.
    }

    let sourceJSON: StaticString = "{\"objectId\":\"00000000-0000-4000-8000-000000000123\",\"objectType\":\"coaty.IoSource\",\"name\":\"source\",\"coreType\":\"IoSource\",\"valueType\":\"com.example.Bool\"}"
    _ = try builder.ioSource(metadata: Object<IoSourceMetadata>(decoding: ByteSlice(bytes: sourceJSON.utf8Start, length: sourceJSON.utf8CodeUnitCount)), as: Bool.self)
    let definition = try builder.finish()
    #expect(definition.eventStreamCount == 0)
    #expect(definition.moduleCount == 4)
    #expect(definition.ioEndpointCount == 1)
}

@Test("Basic routing matches scoped endpoints and emits a stable association")
func basicRoutingMatchesScopedEndpoints() async throws {
    let externalRoute = "gnostic/1/workspaces/11111111-1111-4111-8111-111111111111/agents/22222222-2222-4222-8222-222222222222/tools/33333333-3333-4333-8333-333333333333/requests"
    #expect(externalRoute.utf8.count > 128)
    #expect(externalRoute.utf8.count <= WireBufferConfig.maxTopicLength)
    let identity = try RuntimeIdentity(
        id: objectID("00000000-0000-4000-8000-000000000101").uuid,
        name: "routing-test"
    )
    var builder = try RuntimeBuilder(identity: identity, namespace: "routing-test")
    let contextJSON: StaticString = "{\"objectId\":\"00000000-0000-4000-8000-000000000102\",\"objectType\":\"coaty.IoContext\",\"name\":\"context\",\"coreType\":\"IoContext\"}"
    let sourceJSON: StaticString = "{\"objectId\":\"00000000-0000-4000-8000-000000000103\",\"objectType\":\"coaty.IoSource\",\"name\":\"source\",\"coreType\":\"IoSource\",\"parentObjectId\":\"00000000-0000-4000-8000-000000000102\",\"valueType\":\"com.example.Bool\",\"externalRoute\":\"gnostic/1/workspaces/11111111-1111-4111-8111-111111111111/agents/22222222-2222-4222-8222-222222222222/tools/33333333-3333-4333-8333-333333333333/requests\"}"
    let actorJSON: StaticString = "{\"objectId\":\"00000000-0000-4000-8000-000000000104\",\"objectType\":\"coaty.IoActor\",\"name\":\"actor\",\"coreType\":\"IoActor\",\"parentObjectId\":\"00000000-0000-4000-8000-000000000102\",\"valueType\":\"com.example.Bool\"}"
    let context = try Object<IoContext>(decoding: ByteSlice(
        bytes: contextJSON.utf8Start,
        length: contextJSON.utf8CodeUnitCount
    ))
    let source = try builder.ioSource(
        metadata: try Object<IoSourceMetadata>(decoding: ByteSlice(
            bytes: sourceJSON.utf8Start,
            length: sourceJSON.utf8CodeUnitCount
        )),
        as: Bool.self,
        externalRoute: try ExternalIoRoute(externalRoute)
    )
    let actor = try builder.ioActor(
        metadata: try Object<IoActorMetadata>(decoding: ByteSlice(
            bytes: actorJSON.utf8Start,
            length: actorJSON.utf8CodeUnitCount
        )),
        as: Bool.self
    ) { _, _ in }
    try builder.basicIoRouting(context: context)
    let transport = RoutingRecordingTransport()
    let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)

    try await runtime.start()
    let association = await transport.waitForPublication(containing: externalRoute)
    #expect(association)
    #expect(source.id != actor.id)
    await runtime.stop()
}

/// Sources with different value types belong to different routing groups, but
/// the association limit covers the whole policy.
@Test("the association limit holds across value types and every association is released")
func associationLimitCoversAllValueTypes() async throws {
    let identity = try RuntimeIdentity(id: objectID("00000000-0000-4000-8000-000000000131").uuid, name: "routing-limit")
    var builder = try RuntimeBuilder(identity: identity, namespace: "routing-limit")
    let context = try Object<IoContext>(decoding: slice("{\"objectId\":\"00000000-0000-4000-8000-000000000132\",\"objectType\":\"coaty.IoContext\",\"name\":\"context\",\"coreType\":\"IoContext\"}"))
    _ = try builder.ioSource(
        metadata: Object<IoSourceMetadata>(decoding: slice("{\"objectId\":\"00000000-0000-4000-8000-000000000133\",\"objectType\":\"coaty.IoSource\",\"name\":\"source\",\"coreType\":\"IoSource\",\"parentObjectId\":\"00000000-0000-4000-8000-000000000132\",\"valueType\":\"com.example.First\"}")),
        as: Bool.self
    )
    _ = try builder.ioSource(
        metadata: Object<IoSourceMetadata>(decoding: slice("{\"objectId\":\"00000000-0000-4000-8000-000000000134\",\"objectType\":\"coaty.IoSource\",\"name\":\"source\",\"coreType\":\"IoSource\",\"parentObjectId\":\"00000000-0000-4000-8000-000000000132\",\"valueType\":\"com.example.Second\"}")),
        as: Bool.self
    )
    _ = try builder.ioActor(
        metadata: Object<IoActorMetadata>(decoding: slice("{\"objectId\":\"00000000-0000-4000-8000-000000000135\",\"objectType\":\"coaty.IoActor\",\"name\":\"actor\",\"coreType\":\"IoActor\",\"parentObjectId\":\"00000000-0000-4000-8000-000000000132\",\"valueType\":\"com.example.First\"}")),
        as: Bool.self
    ) { _, _ in }
    _ = try builder.ioActor(
        metadata: Object<IoActorMetadata>(decoding: slice("{\"objectId\":\"00000000-0000-4000-8000-000000000136\",\"objectType\":\"coaty.IoActor\",\"name\":\"actor\",\"coreType\":\"IoActor\",\"parentObjectId\":\"00000000-0000-4000-8000-000000000132\",\"valueType\":\"com.example.Second\"}")),
        as: Bool.self
    ) { _, _ in }
    try builder.basicIoRouting(context: context, limits: IoRoutingLimits(maximumAssociations: 1))
    let transport = RoutingRecordingTransport()
    let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)

    try await runtime.start()
    #expect(await transport.waitForPublication(containing: "associatingRoute"))
    // Leave time for the second value type to publish an association too.
    try await Task.sleep(for: .milliseconds(200))
    await runtime.stop()

    let associations = await transport.publications(containing: "ioSourceId")
    let established = associations.filter { $0.contains("associatingRoute") }
    #expect(established.count == 1)
    #expect(associations.count - established.count == established.count)
}

@Test("routing follows peer endpoints in payloads above 2,048 bytes")
func routingReadsLargePayloads() async throws {
    let transport = RoutingRecordingTransport()
    let runtime = AxolotyRuntime(definition: try hostedRoutingDefinition(), transport: transport)
    try await runtime.start()
    let peer = "00000000-0000-4000-8000-000000000143"
    let source = "00000000-0000-4000-8000-000000000144"
    let actor = "00000000-0000-4000-8000-000000000145"
    let padding = String(repeating: "x", count: 3_000)
    for (id, type) in [(source, "IoSource"), (actor, "IoActor")] {
        let payload = #"{"object":{"objectId":"\#(id)","objectType":"coaty.\#(type)","name":"\#(type)","coreType":"\#(type)","parentObjectId":"\#(routingContextID)","valueType":"com.example.Bool"},"privateData":{"padding":"\#(padding)"}}"#
        #expect(await runtime.receive(.profile(
            route: "coaty/3/routing-large/ADV:\(type)/\(peer)", payload: Array(payload.utf8), nowMS: 1
        )) == .accepted)
    }
    #expect(await transport.waitForPublication(containing: "associatingRoute"))

    let unknownIDs = (0..<60).map { "\"00000000-0000-4000-8000-0000000009\($0 + 10)\"" }
    let deadvertise = #"{"objectIds":[\#(unknownIDs.joined(separator: ",")),"\#(actor)"]}"#
    #expect(deadvertise.utf8.count > 2_048)
    #expect(await runtime.receive(.profile(
        route: "coaty/3/routing-large/DAD/\(peer)", payload: Array(deadvertise.utf8), nowMS: 2
    )) == .accepted)
    try await waitUntil("released association") {
        await transport.publications(containing: "ioSourceId").contains { !$0.contains("associatingRoute") }
    }
    await runtime.stop()
}

@Test("a peer that withdraws its endpoints and advertises them again is associated again")
func routingAppliesEndpointEventsInOrder() async throws {
    let transport = RoutingRecordingTransport()
    let runtime = AxolotyRuntime(definition: try hostedRoutingDefinition(), transport: transport)
    try await runtime.start()
    await firstPeer.advertise(to: runtime)
    for round in 1...20 {
        try await waitUntil("association \(round)") {
            await transport.associations(of: firstPeer).count { $0 } == round
        }
        #expect(await runtime.receive(firstPeer.withdrawal) == .accepted)
        await firstPeer.advertise(to: runtime)
    }
    try await waitUntil("last association") { await transport.associations(of: firstPeer).count { $0 } == 21 }
    #expect(await transport.associations(of: firstPeer).last == true)
    await runtime.stop()
}

@Test("endpoints withdrawn while the runtime reconnects do not stay associated")
func routingReleasesEndpointsWithdrawnDuringReconnect() async throws {
    let transport = RoutingRecordingTransport()
    let runtime = AxolotyRuntime(definition: try hostedRoutingDefinition(), transport: transport)
    try await runtime.start()
    for round in 1...20 {
        await firstPeer.advertise(to: runtime)
        try await waitUntil("association in round \(round)") {
            await transport.associations(of: firstPeer).last == true
        }

        async let reconnected: Void = runtime.reconnect()
        try await waitUntil("restart in round \(round)", pollInterval: .zero) { await transport.starts == round + 1 }
        try await waitUntil("withdrawal in round \(round)", pollInterval: .zero) {
            await runtime.receive(firstPeer.withdrawal) == .accepted
        }
        await reconnected
        // Routing applies events in order: once it reacts to the next peer, it
        // has handled the withdrawal.
        let handled = await transport.associations(of: secondPeer).count
        await secondPeer.advertise(to: runtime)
        #expect(await runtime.receive(secondPeer.withdrawal) == .accepted)
        try await waitUntil("next peer in round \(round)") {
            let associations = await transport.associations(of: secondPeer)
            return associations.count > handled && associations.last == false
        }
        try #require(await transport.associations(of: firstPeer).last == false, "round \(round)")
    }
    await runtime.stop()
}

@Test("routing reports an endpoint advertisement that it cannot decode")
func routingReportsUndecodableEndpoints() async throws {
    let runtime = AxolotyRuntime(definition: try hostedRoutingDefinition(), transport: RoutingRecordingTransport())
    var diagnostics = await runtime.diagnostics().makeAsyncIterator()
    try await runtime.start()
    let payload = #"{"object":{"objectId":"00000000-0000-4000-8000-000000000144","objectType":"coaty.IoSource","name":"source","coreType":"IoSource"}}"#
    #expect(await runtime.receive(.profile(
        route: "coaty/3/routing-large/ADV:IoSource/00000000-0000-4000-8000-000000000143", payload: Array(payload.utf8), nowMS: 1
    )) == .accepted)

    var diagnostic: RuntimeDiagnostic
    repeat {
        diagnostic = try await nextValue(&diagnostics)
    } while diagnostic.kind != .malformedPayload
    #expect(diagnostic.detail.contains("Advertise"))
    await runtime.stop()
}

@Test("a runtime with a routing module refuses to start on axoloty/1")
func routingRequiresCoatyProfile() async throws {
    let runtime = AxolotyRuntime(
        definition: try hostedRoutingDefinition(),
        transport: RoutingRecordingTransport(wireProfile: .axoloty1CBOR)
    )
    let error = await #expect(throws: AxolotyError.self) { try await runtime.start() }
    guard case .invalidConfiguration(option: "modules", reason: _) = error else {
        Issue.record("expected invalidConfiguration, got \(String(describing: error))")
        return
    }
}

private let routingContextID = "00000000-0000-4000-8000-000000000142"

private func hostedRoutingDefinition() throws -> RuntimeDefinition {
    var builder = try RuntimeBuilder(
        sourceID: .zero,
        namespace: "routing-large",
        capacities: RuntimeCapacities(hosted: RuntimeHostedLimits(maximumPayloadBytes: 16_384), base: RuntimeCapacities())
    )
    try builder.basicIoRouting(context: Object<IoContext>(decoding: slice(
        #"{"objectId":"00000000-0000-4000-8000-000000000142","objectType":"coaty.IoContext","name":"context","coreType":"IoContext"}"#
    )))
    return try builder.finish()
}

/// A remote peer with one IoSource and one IoActor in the routing context.
private struct RoutingPeer: Sendable {
    let source: String
    let actor: String
    let valueType: String

    var withdrawal: RuntimeInboundFrame {
        frame("DAD", #"{"objectIds":["\#(source)","\#(actor)"]}"#)
    }

    func advertise(to runtime: AxolotyRuntime) async {
        for (id, type) in [(source, "IoSource"), (actor, "IoActor")] {
            #expect(await runtime.receive(frame(
                "ADV:\(type)",
                #"{"object":{"objectId":"\#(id)","objectType":"coaty.\#(type)","name":"\#(type)","coreType":"\#(type)","parentObjectId":"\#(routingContextID)","valueType":"\#(valueType)"}}"#
            )) == .accepted)
        }
    }

    private func frame(_ event: String, _ payload: String) -> RuntimeInboundFrame {
        .profile(
            route: "coaty/3/routing-large/\(event)/00000000-0000-4000-8000-000000000143",
            payload: Array(payload.utf8),
            nowMS: 1
        )
    }
}

private let firstPeer = RoutingPeer(
    source: "00000000-0000-4000-8000-000000000151",
    actor: "00000000-0000-4000-8000-000000000152",
    valueType: "com.example.First"
)
private let secondPeer = RoutingPeer(
    source: "00000000-0000-4000-8000-000000000153",
    actor: "00000000-0000-4000-8000-000000000154",
    valueType: "com.example.Second"
)

private func slice(_ value: StaticString) -> ByteSlice {
    ByteSlice(bytes: value.utf8Start, length: value.utf8CodeUnitCount)
}

private func objectID(_ value: StaticString) -> ObjectID {
    ObjectID(bytes: ByteSlice(bytes: value.utf8Start, length: value.utf8CodeUnitCount))!
}

private actor RoutingRecordingTransport: AxolotyRuntimeTransport {
    nonisolated var capabilities: RuntimeTransportCapabilities { [] }
    nonisolated let wireProfile: WireProfile
    nonisolated let maximumPayloadBytes = 16_384
    private var publications: [[UInt8]] = []
    private(set) var starts = 0

    init(wireProfile: WireProfile = .coaty3JSON) { self.wireProfile = wireProfile }

    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
        lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) {
        _ = (receive, lastWill)
        starts += 1
    }
    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async { _ = handler }
    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        guard case .publish(let publication) = effect else { return }
        publications.append(publication.payload)
    }
    func stop() async {}
    func publications(containing text: String) -> [String] {
        publications.map { String(decoding: $0, as: UTF8.self) }.filter { $0.contains(text) }
    }
    /// Whether each published Associate event for the peer sets an association.
    func associations(of peer: RoutingPeer) -> [Bool] {
        publications(containing: "ioSourceId").filter { $0.contains(peer.source) }.map { $0.contains("associatingRoute") }
    }
    func waitForPublication(containing text: String) async -> Bool {
        for _ in 0..<100 {
            if publications.contains(where: { String(decoding: $0, as: UTF8.self).contains(text) }) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }
}
