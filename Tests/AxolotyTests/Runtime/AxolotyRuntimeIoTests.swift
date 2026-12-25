// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
import AxolotyProtocol
import AxolotyTestSupport
@_spi(AxolotyProtocol) import AxolotyWire
import Foundation
import Testing
@testable import Axoloty

@Suite("Host typed IO")
struct AxolotyRuntimeIoTests {
    @Test("builder seals typed and dynamic endpoint registrations")
    func builderRegistration() throws {
        let identity = try RuntimeIdentity(
            id: ObjectID(bytes: ByteSlice(bytes: "00000000-0000-4000-8000-000000000091", length: 36))!.uuid,
            name: "host-io"
        )
    var builder = try RuntimeBuilder(identity: identity, namespace: "host-io")
        let sourceJSON: StaticString = "{\"objectId\":\"00000000-0000-4000-8000-000000000092\",\"objectType\":\"coaty.IoSource\",\"name\":\"source\",\"coreType\":\"IoSource\",\"valueType\":\"com.example.Bool\"}"
        let actorJSON: StaticString = "{\"objectId\":\"00000000-0000-4000-8000-000000000093\",\"objectType\":\"coaty.IoActor\",\"name\":\"actor\",\"coreType\":\"IoActor\",\"valueType\":\"com.example.Bool\"}"
        let source = try builder.ioSource(
            metadata: try Object<IoSourceMetadata>(decoding: ByteSlice(
                bytes: sourceJSON.utf8Start,
                length: sourceJSON.utf8CodeUnitCount
            )),
            as: Bool.self
        )
        let actor = try builder.ioActor(
            metadata: try Object<IoActorMetadata>(decoding: ByteSlice(
                bytes: actorJSON.utf8Start,
                length: actorJSON.utf8CodeUnitCount
            )),
            as: Bool.self
        ) { _, _ in }
        let sealed = try builder.finish()
        #expect(sealed.ioEndpointCount == 2)
        #expect(source.id != actor.id)
    }

    @Test("catalogue capacity bounds endpoint registration")
    func catalogueCapacity() throws {
        let identity = try RuntimeIdentity(
            id: ObjectID(bytes: ByteSlice(bytes: "00000000-0000-4000-8000-0000000000a1", length: 36))!.uuid,
            name: "catalogue-limit"
        )
        let capacities = try RuntimeCapacities(ioEndpoints: 64, ioCatalogue: 1)
    var builder = try RuntimeBuilder(
            identity: identity,
            namespace: "catalogue-limit",
            capacities: capacities
        )
        func metadata(_ id: StaticString) throws -> Object<IoSourceMetadata> {
            try Object<IoSourceMetadata>(decoding: ByteSlice(bytes: id.utf8Start, length: id.utf8CodeUnitCount))
        }
        _ = try builder.ioSource(
            metadata: metadata("{\"objectId\":\"00000000-0000-4000-8000-0000000000a2\",\"objectType\":\"coaty.IoSource\",\"name\":\"source\",\"coreType\":\"IoSource\",\"valueType\":\"com.example.Bool\"}"),
            as: Bool.self
        )
        do {
            _ = try builder.ioSource(
                metadata: metadata("{\"objectId\":\"00000000-0000-4000-8000-0000000000a3\",\"objectType\":\"coaty.IoSource\",\"name\":\"source\",\"coreType\":\"IoSource\",\"valueType\":\"com.example.Bool\"}"),
                as: Bool.self
            )
            Issue.record("second endpoint exceeded the configured catalogue capacity")
        } catch {
            guard case let AxolotyError.caught(underlying) = error,
                  let protocolError = underlying as? ProtocolError else {
                Issue.record("catalogue saturation did not preserve ProtocolError")
                return
            }
            #expect(protocolError.code == .capacityExceeded)
        }
    }

    @Test("host IO lifecycle publishes endpoint advertisements and deadvertisements")
    func endpointLifecycleWirePublications() async throws {
        let identity = try RuntimeIdentity(
            id: ObjectID(bytes: ByteSlice(bytes: "00000000-0000-4000-8000-0000000000b1", length: 36))!.uuid,
            name: "host-io-wire"
        )
        var builder = try RuntimeBuilder(identity: identity, namespace: "host-io-wire")
        let sourceID = "00000000-0000-4000-8000-0000000000b2"
        let actorID = "00000000-0000-4000-8000-0000000000b3"
        let sourceJSON: StaticString = "{\"objectId\":\"00000000-0000-4000-8000-0000000000b2\",\"objectType\":\"coaty.IoSource\",\"name\":\"source\",\"coreType\":\"IoSource\",\"valueType\":\"com.example.Bool\"}"
        let actorJSON: StaticString = "{\"objectId\":\"00000000-0000-4000-8000-0000000000b3\",\"objectType\":\"coaty.IoActor\",\"name\":\"actor\",\"coreType\":\"IoActor\",\"valueType\":\"com.example.Bool\"}"
        let sourceHandle = try builder.ioSource(
            metadata: try Object<IoSourceMetadata>(decoding: ByteSlice(
                bytes: sourceJSON.utf8Start,
                length: sourceJSON.utf8CodeUnitCount
            )),
            as: Bool.self,
            externalRoute: try ExternalIoRoute("plant/line-7/temperature")
        )
        let actorHandle = try builder.ioActor(
            metadata: try Object<IoActorMetadata>(decoding: ByteSlice(
                bytes: actorJSON.utf8Start,
                length: actorJSON.utf8CodeUnitCount
            )),
            as: Bool.self
        ) { _, _ in }
        let transport = TestTransport()
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)

        try await runtime.start()
        let startup = await transport.publications()
        let owner = CoatyRoute.uuidString(identity.id)
        let url = try #require(Bundle.module.url(forResource: "axoloty-io-lifecycle", withExtension: "json"))
        let replay = try JSONDecoder().decode(IoLifecycleReplay.self, from: Data(contentsOf: url))
        #expect(startup.map(\.route) == replay.advertisements.map(\.topic))
        #expect(startup.map { String(decoding: $0.payload, as: UTF8.self) } == replay.advertisements.map(\.payload))
        let will = try #require(await transport.lastWills.first ?? nil)
        #expect(will.topic == replay.will.topic)
        #expect(will.payload == Array(replay.will.payload.utf8))
        await runtime.reconnect()
        #expect(await transport.lastWills == [will, will])
        #expect(await transport.publications() == startup + startup)
        await runtime.stop()
        let shutdown = await transport.publications()
        let withdrawals = shutdown.dropFirst(startup.count * 2)
        #expect(withdrawals.map(\.payload) == [sourceID, actorID, owner].map {
            Array(#"{"objectIds":["\#($0)"]}"#.utf8)
        })
        #expect(withdrawals.allSatisfy { $0.route == "coaty/3/host-io-wire/DAD/\(owner)" })
        #expect(sourceHandle.id != actorHandle.id)
    }

    /// The identity takes one of the 64 places. As JSON, 52 IDs fill the default
    /// payload limit of 2,048 bytes.
    @Test("a runtime with an identity and the most endpoints that fit starts", arguments: [
        (WireProfile.coaty3JSON, 51), (.axoloty1CBOR, 63),
    ])
    func willNamesEveryEndpoint(profile: WireProfile, endpoints: Int) async throws {
        func endpointID(_ index: Int) -> String {
            "00000000-0000-4000-8000-0000000001" + (index < 16 ? "0" : "") + String(index, radix: 16)
        }
        let identity = try RuntimeIdentity(id: try #require(UUID16(parsing: endpointID(endpoints))), name: "many-endpoints")
        var builder = try RuntimeBuilder(identity: identity, namespace: "many-endpoints")
        for index in 0..<endpoints {
            _ = try builder.ioSource(metadata: runtimeIoSourceMetadata(endpointID(index)), as: Bool.self)
        }
        let transport = TestTransport(wireProfile: profile)
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()

        let will = try #require(await transport.lastWills.first ?? nil)
        var withdrawn: Set<UUID16> = []
        try will.payload.withUnsafeBufferPointer { buffer in
            let codec = WireCodec(profile: profile, maximumPayloadBytes: buffer.count)
            try codec.reader(bytes: buffer.baseAddress!, length: buffer.count).readIdentifierElements("objectIds") { id in
                if let id { withdrawn.insert(id) }
            }
        }
        #expect(withdrawn == Set((0...endpoints).compactMap { UUID16(parsing: endpointID($0)) }))
        await runtime.stop()
    }

    @Test("host raw actor receives all 17 JSON-start non-JSON payloads while JSON actor rejects malformed JSON and empty payloads reject")
    func hostRawVsJsonAndEmptyAdmission() async throws {
        let identity = try RuntimeIdentity(
            id: ObjectID(bytes: ByteSlice(bytes: "00000000-0000-4000-8000-0000000000c0", length: 36))!.uuid,
            name: "host-raw-gate"
        )
        let profileSourceID = "00000000-0000-4000-8000-0000000000c1"
        let externalSourceID = "00000000-0000-4000-8000-0000000000c4"
        let rawActorID = "00000000-0000-4000-8000-0000000000c2"
        let jsonActorID = "00000000-0000-4000-8000-0000000000c3"
        let dynamicJsonActorID = "00000000-0000-4000-8000-0000000000c5"
        let externalRoute = "external/host-raw"
        let externalJsonRoute = "external/host-json"
        let collector = HostIoDeliveryCollector()

        var builder = try RuntimeBuilder(identity: identity, namespace: "host-raw")
        let rawActorMetadata: StaticString = "{\"objectId\":\"00000000-0000-4000-8000-0000000000c2\",\"objectType\":\"coaty.IoActor\",\"name\":\"raw\",\"coreType\":\"IoActor\",\"valueType\":\"com.example.raw\"}"
        let jsonActorMetadata: StaticString = "{\"objectId\":\"00000000-0000-4000-8000-0000000000c3\",\"objectType\":\"coaty.IoActor\",\"name\":\"json\",\"coreType\":\"IoActor\",\"valueType\":\"com.example.Bool\"}"
        let dynamicJsonActorMetadata: StaticString = "{\"objectId\":\"00000000-0000-4000-8000-0000000000c5\",\"objectType\":\"coaty.IoActor\",\"name\":\"dynamic-json\",\"coreType\":\"IoActor\",\"valueType\":\"com.example.json\"}"
        _ = try builder.dynamicIoActor(
            metadata: Object<IoActorMetadata>(decoding: ByteSlice(
                bytes: rawActorMetadata.utf8Start,
                length: rawActorMetadata.utf8CodeUnitCount
            )),
            representation: .binary
        ) { value, context in
            guard case .binary(let bytes) = value else { return }
            let owned: [UInt8] = bytes.withBytes { $0.ownedBytes() }
            await collector.recordRaw(routeKind: context.routeKind, payload: owned)
        }
        _ = try builder.ioActor(
            metadata: Object<IoActorMetadata>(decoding: ByteSlice(
                bytes: jsonActorMetadata.utf8Start,
                length: jsonActorMetadata.utf8CodeUnitCount
            )),
            as: Bool.self
        ) { value, context in
            await collector.recordJSON(routeKind: context.routeKind, value: value)
        }
        _ = try builder.dynamicIoActor(
            metadata: Object<IoActorMetadata>(decoding: ByteSlice(
                bytes: dynamicJsonActorMetadata.utf8Start,
                length: dynamicJsonActorMetadata.utf8CodeUnitCount
            )),
            representation: .json
        ) { value, context in
            guard case .json(let bytes) = value else { return }
            let owned: [UInt8] = bytes.withBytes { $0.ownedBytes() }
            await collector.recordDynamicJSON(routeKind: context.routeKind, payload: owned)
        }

        let transport = TestTransport(wireProfile: .coaty3JSON)
        let runtime = AxolotyRuntime(definition: try builder.finish(), transport: transport)
        try await runtime.start()
        defer { Task { await runtime.stop() } }

        for (sourceID, actorID, route) in [
            (profileSourceID, rawActorID, "coaty/io-raw"),
            (profileSourceID, jsonActorID, "coaty/io-json"),
            (externalSourceID, rawActorID, externalRoute),
            (externalSourceID, dynamicJsonActorID, externalJsonRoute),
        ] {
            let asc = "{\"ioSourceId\":\"\(sourceID)\",\"ioActorId\":\"\(actorID)\",\"associatingRoute\":\"\(route)\"}"
            #expect(await runtime.receive(.profile(
                route: "coaty/3/host-raw/ASC:ctx/\(sourceID)",
                payload: Array(asc.utf8),
                nowMS: 1
            )) == .accepted)
        }

        let jsonStartPayloads: [[UInt8]] = [
            [0x22, 0x61, 0x62, 0x63],
            [0x2D, 0x00, 0x01, 0x02],
        ] + (UInt8(0x30)...UInt8(0x39)).map { digit in
            [digit, 0x33, 0x2E, 0x35, 0x20, 0x43]
        } + [
            [0x5B, 0x00, 0x01],
            [0x66, 0x61, 0x6C, 0x73],
            [0x6E, 0x75, 0x6C, 0x21],
            [0x74, 0x72, 0x75, 0x21],
            [0x7B, 0x00, 0x00, 0x00],
        ]
        #expect(jsonStartPayloads.count == 17)

        var expectedRaw: [(IoRouteKind, [UInt8])] = []
        var nowMS: UInt32 = 10
        for raw in jsonStartPayloads {
            #expect(await runtime.receive(.profile(
                route: "coaty/3/host-raw/IOV/\(profileSourceID)",
                payload: raw,
                nowMS: nowMS
            )) == .accepted)
            expectedRaw.append((.coaty, raw))
            try await waitUntil("host raw actor to receive profile delivery") {
                await collector.rawDeliveries.count == expectedRaw.count
            }

            #expect(await runtime.receive(.externalIo(
                route: externalRoute,
                payload: raw,
                nowMS: nowMS &+ 1
            )) == .accepted)
            expectedRaw.append((.external, raw))
            try await waitUntil("host raw actor to receive external delivery") {
                await collector.rawDeliveries.count == expectedRaw.count
            }
            nowMS &+= 2
        }

        let deliveredRaw = await collector.rawDeliveries
        #expect(deliveredRaw.count == expectedRaw.count)
        for (actual, expected) in zip(deliveredRaw, expectedRaw) {
            #expect(actual.0 == expected.0)
            #expect(actual.1 == expected.1)
        }
        #expect(await collector.jsonDeliveries.isEmpty)

        // Malformed JSON is still rejected at the dynamic JSON actor boundary on external routes.
        #expect(await runtime.receive(.externalIo(
            route: externalJsonRoute,
            payload: Array("{bad".utf8),
            nowMS: nowMS
        )) == .accepted)
        nowMS &+= 1

        // Valid JSON still reaches both typed and dynamic JSON actors.
        #expect(await runtime.receive(.profile(
            route: "coaty/3/host-raw/IOV/\(profileSourceID)",
            payload: Array("true".utf8),
            nowMS: nowMS
        )) == .accepted)
        #expect(await runtime.receive(.externalIo(
            route: externalJsonRoute,
            payload: Array("{\"ok\":true}".utf8),
            nowMS: nowMS &+ 1
        )) == .accepted)
        try await waitUntil("host JSON actors to receive valid values") {
            let rawCount = await collector.rawDeliveries.count
            let typedCount = await collector.jsonDeliveries.count
            let dynamicCount = await collector.dynamicJsonDeliveries.count
            return rawCount == expectedRaw.count + 1 && typedCount == 1 && dynamicCount == 1
        }
        #expect(await collector.jsonDeliveries.first?.1 == true)
        #expect(await collector.dynamicJsonDeliveries.first?.1 == Array("{\"ok\":true}".utf8))

        // Zero-length raw payloads reject consistently across profile and external routes.
        let emptyProfileReceipt = await runtime.receive(.profile(
            route: "coaty/3/host-raw/IOV/\(profileSourceID)",
            payload: [],
            nowMS: nowMS &+ 2
        ))
        #expect(emptyProfileReceipt == .rejected(.protocol(.malformedPayload)))
        let emptyExternalReceipt = await runtime.receive(.externalIo(
            route: externalRoute,
            payload: [],
            nowMS: nowMS &+ 3
        ))
        #expect(emptyExternalReceipt == .rejected(.protocol(.malformedPayload)))

        // Oversized external IO frames reject with capacityExceeded on non-hosted runtimes too.
        let oversizedExternal = Array(repeating: UInt8(0x41), count: WireBufferConfig.maxPayloadSize + 1)
        let oversizedExternalReceipt = await runtime.receive(.externalIo(
            route: externalRoute,
            payload: oversizedExternal,
            nowMS: nowMS &+ 4
        ))
        #expect(oversizedExternalReceipt == .rejected(.capacityExceeded))
        let finalRawCount = await collector.rawDeliveries.count
        let finalTypedJsonCount = await collector.jsonDeliveries.count
        let finalDynamicJsonCount = await collector.dynamicJsonDeliveries.count
        #expect(finalRawCount == expectedRaw.count + 1)
        #expect(finalTypedJsonCount == 1)
        #expect(finalDynamicJsonCount == 1)
        await runtime.stop()
    }
}

private actor HostIoDeliveryCollector {
    private(set) var rawDeliveries: [(IoRouteKind, [UInt8])] = []
    private(set) var jsonDeliveries: [(IoRouteKind, Bool)] = []
    private(set) var dynamicJsonDeliveries: [(IoRouteKind, [UInt8])] = []

    func recordRaw(routeKind: IoRouteKind, payload: [UInt8]) {
        rawDeliveries.append((routeKind, payload))
    }

    func recordJSON(routeKind: IoRouteKind, value: Bool) {
        jsonDeliveries.append((routeKind, value))
    }

    func recordDynamicJSON(routeKind: IoRouteKind, payload: [UInt8]) {
        dynamicJsonDeliveries.append((routeKind, payload))
    }
}
