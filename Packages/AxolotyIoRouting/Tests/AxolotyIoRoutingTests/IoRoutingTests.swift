// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyIoRouting
import Axoloty
import AxolotyObjectModel
import AxolotyProtocol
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

@Test("late routing registration failure rolls back all provisional streams")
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
        // The five provisional streams must be discarded with the module.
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

private func slice(_ value: StaticString) -> ByteSlice {
    ByteSlice(bytes: value.utf8Start, length: value.utf8CodeUnitCount)
}

private func objectID(_ value: StaticString) -> ObjectID {
    ObjectID(bytes: ByteSlice(bytes: value.utf8Start, length: value.utf8CodeUnitCount))!
}

private actor RoutingRecordingTransport: AxolotyRuntimeTransport {
    nonisolated var capabilities: RuntimeTransportCapabilities { [] }
    private var publications: [[UInt8]] = []

    func start(
        receive: @escaping @Sendable (RuntimeInboundFrame) -> Void,
        lastWill: RuntimeTransportLastWill?
    ) async throws(AxolotyError) { _ = (receive, lastWill) }
    func setFailureHandler(_ handler: @escaping @Sendable (RuntimeTransportFailure) -> Void) async { _ = handler }
    func perform(_ effect: RuntimeTransportEffect) async throws(AxolotyError) {
        guard case .publish(let publication) = effect else { return }
        publications.append(publication.payload)
    }
    func stop() async {}
    func publications(containing text: String) -> [String] {
        publications.map { String(decoding: $0, as: UTF8.self) }.filter { $0.contains(text) }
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
