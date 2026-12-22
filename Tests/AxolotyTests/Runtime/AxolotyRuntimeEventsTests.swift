// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
@testable import Axoloty
import AxolotyObjectModel
import AxolotyProtocol
import AxolotyTestSupport
import AxolotyWire

extension AxolotyRuntimeTests {
    @Test("correlated replies accept the largest namespace allowed for generated topics")
    func correlatedReplyAcceptsLongGeneratedProfileTopic() async throws {
        let namespace = String(repeating: "n", count: 64)
        let correlation = try #require(UUID16(parsing: "55555555-5555-4555-8555-555555555555"))
        let identity = try RuntimeIdentity(
            id: try #require(UUID16(parsing: "44444444-4444-4444-8444-444444444444")),
            name: "axoloty-lifecycle-subject"
        )
        var builder = try RuntimeBuilder(identity: identity, namespace: namespace)
        let stream = try builder.events(
            matching: .correlatedResponse(capability: .returnEvent, correlationID: correlation),
            buffering: .dropOldest(capacity: 2)
        )
        let runtime = AxolotyRuntime(
            definition: try builder.finish(),
            transport: TestTransport()
        )
        try await runtime.start()

        #expect(await runtime.request(.call(
            correlationID: correlation,
            operation: "wire-fixture-operation",
            payload: Array(#"{"parameters":{"operand":7}}"#.utf8),
            timeoutMS: 10_000
        ), nowMS: 1) == .accepted)

        let topic = "coaty/3/\(namespace)/RTN/"
            + "33333333-3333-4333-8333-333333333333/"
            + "55555555-5555-4555-8555-555555555555"
        #expect(topic.utf8.count == 150)
        let payload = Array(#"{"result":{"answer":49,"variant":"original"},"executionInfo":{"responder":"coatyjs-2.4.0"}}"#.utf8)
        let receipt = await runtime.receive(.profile(route: topic, payload: payload, nowMS: 2))
        try #require(receipt == .accepted)

        var iterator = stream.makeAsyncIterator()
        let event = try #require(await iterator.next())
        #expect(event.context.correlationID == correlation)
        #expect(event.value == payload)

        let duplicatePayload = Array(
            #"{"result":{"answer":49,"variant":"duplicate"},"executionInfo":{"responder":"coatyjs-2.4.0"}}"#.utf8
        )
        #expect(await runtime.receive(.profile(
            route: topic,
            payload: duplicatePayload,
            nowMS: 3
        )) == .accepted)
        let duplicate = try await nextValue(&iterator)
        #expect(duplicate.value == duplicatePayload)
        #expect(await runtime.cancel(correlationID: correlation))

        await runtime.stop()
    }

    @Test("wire publication variants emit one logical runtime event")
    func advertiseVariantsDoNotDuplicateRuntimeEvents() async throws {
        let identity = try RuntimeIdentity(id: .zero, name: "semantic-event-test")
        var builder = try RuntimeBuilder(
            identity: identity,
            namespace: "test",
            capacities: try RuntimeCapacities(dispatch: 2)
        )
        _ = try builder.events(
            matching: .family(.advertise),
            buffering: .fail(capacity: 1)
        )
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()

        let payload = Array(#"{"object":{"objectId":"77777777-7777-4777-8777-777777777777","coreType":"CoatyObject","objectType":"com.coaty.test.WireFixture","name":"wire-fixture"}}"#.utf8)
        #expect(await runtime.publish(.advertise(payload)) == .accepted)
        try await waitUntil("all Advertise variants to reach the transport") {
            await transport.sentCount() == 3
        }
        #expect(await transport.sentCount() == 3)
        #expect(await runtime.state() == .running)
        await runtime.stop()
    }

    @Test("advertise selectors match the payload object type")
    func advertiseSelectorMatchesPayloadObjectType() async throws {
        let identity = try RuntimeIdentity(id: .zero, name: "selector-test")
        var builder = try RuntimeBuilder(identity: identity, namespace: "test")
        let stream = try builder.events(
            matching: .advertise(objectType: "com.coaty.test.WireFixture"),
            buffering: .dropOldest(capacity: 2)
        )
        let runtime = AxolotyRuntime(
            definition: try builder.finish(),
            transport: TestTransport()
        )
        try await runtime.start()

        let iterator = RuntimeTestIteratorBox(stream.makeAsyncIterator())
        let receipt = await runtime.receive(.profile(
            route: "coaty/3/test/ADV:CoatyObject/22222222-2222-4222-8222-222222222222",
            payload: Array(#"{"object":{"objectId":"11111111-1111-4111-8111-111111111111","coreType":"CoatyObject","objectType":"com.coaty.test.WireFixture","name":"wire-fixture"}}"#.utf8),
            nowMS: 0
        ))
        #expect(receipt == .accepted)
        let event = try await withThrowingTaskGroup(of: RuntimeEventValue?.self) { group in
            group.addTask { await iterator.next() }
            group.addTask {
                try await Task.sleep(for: .seconds(2))
                throw RuntimeTestTimeout.waitingForAdvertiseEvent
            }
            defer { group.cancelAll() }
            return try #require(try await group.next() ?? nil)
        }
        #expect(event.context.sourceID == UUID16(parsing: "22222222-2222-4222-8222-222222222222"))
        #expect(String(decoding: event.value, as: UTF8.self).contains("com.coaty.test.WireFixture"))
        await runtime.stop()
    }

    @Test("advertise(objectType:) receives local ordinary and peer Advertise events exactly once")
    func advertiseObjectTypeStreamReceivesLocalOrdinaryAndInboundOnce() async throws {
        let identity = try RuntimeIdentity(
            id: try #require(UUID16(parsing: "11111111-1111-4111-8111-111111111111")),
            name: "local-advertise-selector"
        )
        var builder = try RuntimeBuilder(identity: identity, namespace: "test")
        let thermometerStream = try builder.events(
            matching: .advertise(objectType: "com.example.Thermometer"),
            buffering: .dropOldest(capacity: 8)
        )
        let canonicalStream = try builder.events(
            matching: .advertise(objectType: "coaty.CoatyObject"),
            buffering: .dropOldest(capacity: 8)
        )
        let unrelatedStream = try builder.events(
            matching: .advertise(objectType: "com.example.Other"),
            buffering: .dropOldest(capacity: 8)
        )
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()

        let thermometerPayload = Array(
            #"{"object":{"objectId":"22222222-2222-4222-8222-222222222222","coreType":"IoSource","objectType":"com.example.Thermometer","name":"thermometer"}}"#.utf8
        )
        let canonicalPayload = Array(
            #"{"object":{"objectId":"33333333-3333-4333-8333-333333333333","coreType":"CoatyObject","objectType":"coaty.CoatyObject","name":"canonical"}}"#.utf8
        )
        let peerPayload = Array(
            #"{"object":{"objectId":"44444444-4444-4444-8444-444444444444","coreType":"IoSource","objectType":"com.example.Thermometer","name":"peer-thermometer"}}"#.utf8
        )

        #expect(await runtime.publish(.advertise(thermometerPayload)) == .accepted)
        #expect(await runtime.publish(.advertise(canonicalPayload)) == .accepted)

        // 1 (Identity lifecycle) + 2 (IoSource non-canonical) + 1 (CoatyObject canonical) = 4
        try await waitUntil("all ordinary Advertise publications reach transport") {
            await transport.sentCount() == 4
        }
        let routes = await transport.publications().map(\.route)
        #expect(routes == [
            "coaty/3/test/ADV:Identity/11111111-1111-4111-8111-111111111111",
            "coaty/3/test/ADV:IoSource/11111111-1111-4111-8111-111111111111",
            "coaty/3/test/ADV::com.example.Thermometer/11111111-1111-4111-8111-111111111111",
            "coaty/3/test/ADV:CoatyObject/11111111-1111-4111-8111-111111111111"
        ])

        let inboundReceipt = await runtime.receive(.profile(
            route: "coaty/3/test/ADV:IoSource/55555555-5555-4555-8555-555555555555",
            payload: peerPayload,
            nowMS: 10
        ))
        #expect(inboundReceipt == .accepted)

        await runtime.close()

        var thermometerEvents: [RuntimeEventValue] = []
        for await event in thermometerStream { thermometerEvents.append(event) }
        var canonicalEvents: [RuntimeEventValue] = []
        for await event in canonicalStream { canonicalEvents.append(event) }
        var unrelatedEvents: [RuntimeEventValue] = []
        for await event in unrelatedStream { unrelatedEvents.append(event) }

        try #require(thermometerEvents.count == 2)
        #expect(thermometerEvents.map(\.context.provenance) == [.local, .transport])
        #expect(thermometerEvents.map(\.value) == [thermometerPayload, peerPayload])
        try #require(canonicalEvents.count == 1)
        #expect(canonicalEvents[0].context.provenance == .local)
        #expect(canonicalEvents[0].value == canonicalPayload)
        #expect(unrelatedEvents.isEmpty)
    }

    @Test("advertise(objectType:) receives canonical and non-canonical lifecycle Advertise exactly once")
    func advertiseObjectTypeStreamReceivesLifecycleAdvertiseExactlyOnce() async throws {
        let identity = try RuntimeIdentity(
            id: try #require(UUID16(parsing: "11111111-1111-4111-8111-111111111111")),
            name: "lifecycle-advertise-selector"
        )
        var builder = try RuntimeBuilder(identity: identity, namespace: "test")
        let sourceJSON: StaticString = #"{"objectId":"22222222-2222-4222-8222-222222222222","objectType":"coaty.IoSource","name":"thermometer","coreType":"IoSource","valueType":"com.example.Bool"}"#
        _ = try builder.ioSource(
            metadata: try Object<IoSourceMetadata>(decoding: ByteSlice(
                bytes: sourceJSON.utf8Start,
                length: sourceJSON.utf8CodeUnitCount
            )),
            as: Bool.self
        )
        let ioStream = try builder.events(
            matching: .advertise(objectType: "coaty.IoSource"),
            buffering: .dropOldest(capacity: 8)
        )
        let identityStream = try builder.events(
            matching: .advertise(objectType: "coaty.Identity"),
            buffering: .dropOldest(capacity: 8)
        )
        let nonCanonicalStream = try builder.events(
            matching: .advertise(objectType: "com.example.Thermometer"),
            buffering: .dropOldest(capacity: 8)
        )
        let transport = TestTransport()
        let executor = ProtocolExecutor(
            definition: try builder.finish(),
            transport: transport,
            presence: RuntimePresenceEnvironment()
        )
        #expect(await executor.start() == nil)

        let nonCanonicalSourceID = try #require(UUID16(parsing: "33333333-3333-4333-8333-333333333333"))
        let nonCanonicalPayload = Array(
            #"{"object":{"objectId":"33333333-3333-4333-8333-333333333333","coreType":"IoSource","objectType":"com.example.Thermometer","name":"custom-thermometer"}}"#.utf8
        )
        try await executor.publishLifecycle(
            .advertise(sourceID: nonCanonicalSourceID, payload: nonCanonicalPayload),
            epoch: await executor.transportEpoch,
            nowMS: 10
        )

        let routes = await transport.publications().map(\.route)
        #expect(routes == [
            "coaty/3/test/ADV:Identity/11111111-1111-4111-8111-111111111111",
            "coaty/3/test/ADV:IoSource/11111111-1111-4111-8111-111111111111",
            "coaty/3/test/ADV:IoSource/33333333-3333-4333-8333-333333333333",
            "coaty/3/test/ADV::com.example.Thermometer/33333333-3333-4333-8333-333333333333"
        ])

        await executor.close()

        var ioEvents: [RuntimeEventValue] = []
        for await event in ioStream { ioEvents.append(event) }
        var identityEvents: [RuntimeEventValue] = []
        for await event in identityStream { identityEvents.append(event) }
        var nonCanonicalEvents: [RuntimeEventValue] = []
        for await event in nonCanonicalStream { nonCanonicalEvents.append(event) }

        try #require(ioEvents.count == 1)
        #expect(ioEvents[0].context.provenance == .local)
        #expect(ioEvents[0].context.sourceID == identity.id)
        #expect(String(decoding: ioEvents[0].value, as: UTF8.self).contains("coaty.IoSource"))
        try #require(identityEvents.count == 1)
        #expect(identityEvents[0].context.provenance == .local)
        #expect(String(decoding: identityEvents[0].value, as: UTF8.self).contains("coaty.Identity"))
        try #require(nonCanonicalEvents.count == 1)
        #expect(nonCanonicalEvents[0].context.provenance == .local)
        #expect(nonCanonicalEvents[0].value == nonCanonicalPayload)
    }
}
