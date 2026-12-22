// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyObjectModel
import AxolotyProtocol
@_spi(AxolotyExperimental) import AxolotyStaticRuntime
import AxolotyTestSupport
import AxolotyWire
import Testing
@testable import Axoloty

@Suite("Framed static and host trace parity")
struct FramedStaticTraceParityTests {
    private static let namespace = "framed-parity"
    private static let localSource: StaticString = "00000000-0000-4000-8000-000000000801"
    private static let peerSource: StaticString = "00000000-0000-4000-8000-000000000802"
    private static let objectID: StaticString = "11111111-1111-4111-8111-111111111801"

    @Test(
        "Host 8,056-byte runtime and StaticFramedRuntime<4, 8056, 512> match on exact-limit and one-byte-over traces",
        arguments: [WireProfile.coaty3JSON, .axoloty1CBOR]
    )
    func framedHostAndStaticParity(profile: WireProfile) async throws {
        let localUUID = try #require(UUID16(parsing: ByteSlice(bytes: Self.localSource.utf8Start, length: Self.localSource.utf8CodeUnitCount)))
        let peerUUID = try #require(UUID16(parsing: ByteSlice(bytes: Self.peerSource.utf8Start, length: Self.peerSource.utf8CodeUnitCount)))
        let limits = try RuntimeHostedLimits(maximumPayloadBytes: 8_056)
        let capacities = RuntimeCapacities(hosted: limits, base: try RuntimeCapacities())
        var builder = try RuntimeBuilder(
            sourceID: localUUID,
            namespace: Self.namespace,
            capacities: capacities
        )
        let advertiseStream = try builder.events(
            matching: .family(.advertise),
            buffering: .fail(capacity: 4)
        )
        let transport = TestTransport(wireProfile: profile, maximumPayloadBytes: 8_056)
        let host = AxolotyRuntime(
            definition: try builder.finish(),
            transport: transport
        )
        try await host.start()
        defer { await host.stop() }

        var staticRuntime = try StaticFramedRuntime<4, 8056, 512>(
            registryID: ObjectID(uuid: localUUID),
            wireCodec: WireCodec(profile: profile)
        )

        let prefix = profile == .coaty3JSON ? "coaty/3" : "axoloty/1"
        let exactAdvertise = try Self.makeAdvertisePayload(profile: profile, targetBytes: 8_056)
        let overAdvertise = try Self.makeAdvertisePayload(profile: profile, targetBytes: 8_057)
        #expect(exactAdvertise.count == 8_056)
        #expect(overAdvertise.count == 8_057)

        let peerTopic = "\(prefix)/\(Self.namespace)/ADV:CoatyObject/\(Self.peerSource)"
        let hostInboundOK = await host.receive(.profile(route: peerTopic, payload: exactAdvertise, nowMS: 1))
        let staticInboundOK = Array(peerTopic.utf8).withUnsafeBufferPointer { topic in
            exactAdvertise.withUnsafeBufferPointer { payload in
                staticRuntime.receive(
                    topic: ByteSlice(bytes: topic.baseAddress!, length: topic.count),
                    payload: ByteSlice(bytes: payload.baseAddress!, length: payload.count),
                    nowMS: 1
                )
            }
        }
        #expect(hostInboundOK == .accepted)
        #expect(staticInboundOK == .accepted)

        var staticDeliveredPayloads: [[UInt8]] = []
        staticRuntime.drain { action in
            if case .deliver(let delivery) = action.owned() {
                staticDeliveredPayloads.append(delivery.payload)
            }
        }
        var iterator = advertiseStream.makeAsyncIterator()
        let hostEvent = await iterator.next()
        #expect(staticDeliveredPayloads == [exactAdvertise])
        #expect(hostEvent?.value == exactAdvertise)
        let hostObsAfterAccept = await host.conformanceObservation()
        #expect(Self.stateIDs(staticRuntime) == hostObsAfterAccept.state.activeObjectIDs)

        // One byte over (8,057 B) rejects identically and leaves state unchanged.
        let hostInboundOver = await host.receive(.profile(route: peerTopic, payload: overAdvertise, nowMS: 2))
        let staticInboundOver = Array(peerTopic.utf8).withUnsafeBufferPointer { topic in
            overAdvertise.withUnsafeBufferPointer { payload in
                staticRuntime.receive(
                    topic: ByteSlice(bytes: topic.baseAddress!, length: topic.count),
                    payload: ByteSlice(bytes: payload.baseAddress!, length: payload.count),
                    nowMS: 2
                )
            }
        }
        #expect(hostInboundOver == .rejected(.capacityExceeded))
        #expect(staticInboundOver == .rejected(.capacityExceeded))
        #expect(staticRuntime.actionCount == 0)
        let hostObsAfterInboundOver = await host.conformanceObservation()
        #expect(Self.stateIDs(staticRuntime) == hostObsAfterInboundOver.state.activeObjectIDs)

        // Outbound 8,056-byte Channel succeeds identically; 8,057-byte Channel rejects identically.
        let channelName = "framed-telemetry"
        let channelNameLiteral: StaticString = "framed-telemetry"
        let exactChannelPayload = try Self.makeChannelPayload(profile: profile, targetBytes: 8_056)
        let overChannelPayload = try Self.makeChannelPayload(profile: profile, targetBytes: 8_057)
        #expect(exactChannelPayload.count == 8_056)
        #expect(overChannelPayload.count == 8_057)

        let hostOutboundOK = await host.publish(.channel(identifier: channelName, payload: exactChannelPayload), nowMS: 3)
        let staticOutboundOK = try exactChannelPayload.withUnsafeBufferPointer { bytes in
            let op = try ProtocolLocalOperation(
                capability: .channel,
                sourceID: localUUID,
                payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count),
                operationName: ByteSlice(bytes: channelNameLiteral.utf8Start, length: channelNameLiteral.utf8CodeUnitCount)
            )
            return staticRuntime.send(op, nowMS: 3)
        }
        #expect(hostOutboundOK == .accepted)
        #expect(staticOutboundOK == .accepted)
        var staticPublished: [(topic: String, payload: [UInt8])] = []
        staticRuntime.drain { action in
            if case .publish(let publication) = action.owned(),
               case .profile(let filter, let kind) = publication.target,
               let route = try? CoatyRoute.route(
                   for: publication.routingKey,
                   namespace: Self.namespace,
                   eventTypeFilter: filter,
                   eventTypeFilterKind: kind,
                   profile: profile
               ) {
                staticPublished.append((route, publication.payload))
            }
        }
        try await waitUntil("hosted outbound channel reaches transport") {
            await transport.lastSent()?.payload.count == 8_056
        }
        let hostSent = await transport.lastSent()
        #expect(staticPublished.count == 1)
        #expect(hostSent?.route == staticPublished.first?.topic)
        #expect(hostSent?.payload == staticPublished.first?.payload)
        let hostObsAfterOutbound = await host.conformanceObservation()
        #expect(Self.stateIDs(staticRuntime) == hostObsAfterOutbound.state.activeObjectIDs)

        let hostOutboundOver = await host.publish(.channel(identifier: channelName, payload: overChannelPayload), nowMS: 4)
        let staticOutboundOver = try overChannelPayload.withUnsafeBufferPointer { bytes in
            let op = try ProtocolLocalOperation(
                capability: .channel,
                sourceID: localUUID,
                payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count),
                operationName: ByteSlice(bytes: channelNameLiteral.utf8Start, length: channelNameLiteral.utf8CodeUnitCount)
            )
            return staticRuntime.send(op, nowMS: 4)
        }
        #expect(hostOutboundOver == .rejected(.capacityExceeded))
        #expect(staticOutboundOver == .rejected(.capacityExceeded))
        #expect(staticRuntime.actionCount == 0)
        #expect(peerUUID != localUUID)
    }

    private static func stateIDs(_ runtime: borrowing StaticFramedRuntime<4, 8056, 512>) -> [UUID16] {
        var snapshot = ProtocolFixedStateSnapshot<4>()
        runtime.copyState(into: &snapshot)
        return (0..<snapshot.activeObjectCount).compactMap { snapshot.activeObjectIDs[$0] }
    }

    private static func makeAdvertisePayload(profile: WireProfile, targetBytes: Int) throws -> [UInt8] {
        let codec = WireCodec(profile: profile, maximumPayloadBytes: targetBytes + 64)
        func encode(nameLen: Int) throws -> [UInt8] {
            let objStorage = UnsafeMutablePointer<UInt8>.allocate(capacity: targetBytes + 64)
            defer { objStorage.deallocate() }
            var objWriter = codec.writer(buffer: objStorage, capacity: targetBytes + 64)
            try objWriter.beginObject()
            let name = Array(repeating: UInt8(ascii: "n"), count: nameLen)
            try name.withUnsafeBufferPointer { buf throws(WireEncodeError) in
                try objWriter.writeStringField("name", ByteSlice(bytes: buf.baseAddress!, length: buf.count))
            }
            try objWriter.writeComma()
            try objWriter.writeStringField("coreType", ByteSlice(bytes: ("CoatyObject" as StaticString).utf8Start, length: 11))
            try objWriter.writeComma()
            let id = try #require(UUID16(parsing: ByteSlice(bytes: Self.objectID.utf8Start, length: Self.objectID.utf8CodeUnitCount)))
            try objWriter.writeUUIDField("objectId", id)
            try objWriter.writeComma()
            try objWriter.writeStringField("objectType", ByteSlice(bytes: ("coaty.CoatyObject" as StaticString).utf8Start, length: 17))
            try objWriter.endObject()

            let outStorage = UnsafeMutablePointer<UInt8>.allocate(capacity: targetBytes + 64)
            defer { outStorage.deallocate() }
            var outWriter = codec.writer(buffer: outStorage, capacity: targetBytes + 64)
            try outWriter.beginObject()
            try outWriter.writeRawField("object", ByteSlice(bytes: objStorage, length: objWriter.position))
            try outWriter.endObject()
            return Array(UnsafeBufferPointer(start: outStorage, count: outWriter.position))
        }
        let base = try encode(nameLen: 1)
        let delta = targetBytes - base.count
        for adjust in 0...4 {
            for sign in [1, -1] {
                let candidate = try encode(nameLen: max(1, 1 + delta + sign * adjust))
                if candidate.count == targetBytes { return candidate }
            }
        }
        return try encode(nameLen: max(1, 1 + delta))
    }

    private static func makeChannelPayload(profile: WireProfile, targetBytes: Int) throws -> [UInt8] {
        let codec = WireCodec(profile: profile, maximumPayloadBytes: targetBytes + 64)
        func encode(msgLen: Int) throws -> [UInt8] {
            let outStorage = UnsafeMutablePointer<UInt8>.allocate(capacity: targetBytes + 64)
            defer { outStorage.deallocate() }
            var outWriter = codec.writer(buffer: outStorage, capacity: targetBytes + 64)
            try outWriter.beginObject()
            let msg = Array(repeating: UInt8(ascii: "m"), count: msgLen)
            try msg.withUnsafeBufferPointer { buf throws(WireEncodeError) in
                try outWriter.writeStringField("message", ByteSlice(bytes: buf.baseAddress!, length: buf.count))
            }
            try outWriter.endObject()
            return Array(UnsafeBufferPointer(start: outStorage, count: outWriter.position))
        }
        let base = try encode(msgLen: 1)
        let delta = targetBytes - base.count
        for adjust in 0...4 {
            for sign in [1, -1] {
                let candidate = try encode(msgLen: max(1, 1 + delta + sign * adjust))
                if candidate.count == targetBytes { return candidate }
            }
        }
        return try encode(msgLen: max(1, 1 + delta))
    }
}
