// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyStackTestSupport
import Testing
import AxolotyObjectModel
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@_spi(AxolotyExperimental) @testable import AxolotyStaticRuntime
import AxolotyWire

private func framedID(_ literal: StaticString) -> ObjectID {
    ObjectID(bytes: ByteSlice(bytes: literal.utf8Start, length: literal.utf8CodeUnitCount))!
}

private func framedUUID(_ literal: StaticString) -> UUID16 {
    UUID16(parsing: ByteSlice(bytes: literal.utf8Start, length: literal.utf8CodeUnitCount))!
}

private func framedSlice(_ literal: StaticString) -> ByteSlice {
    ByteSlice(bytes: literal.utf8Start, length: literal.utf8CodeUnitCount)
}

private struct FixedSizeBinaryIoValue: BinaryIoValue {
    let bytes: [UInt8]

    init(bytes: [UInt8]) {
        self.bytes = bytes
    }

    init(ioBytes: borrowing ByteSlice) throws(IoValueError) {
        self.bytes = ioBytes.ownedBytes()
    }

    borrowing func encodeIoBytes(into output: inout IoByteOutput) throws(IoValueError) {
        var encodeError: IoValueError?
        bytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            do throws(IoValueError) {
                try output.write(ByteSlice(bytes: base, length: buffer.count))
            } catch {
                encodeError = error
            }
        }
        if let encodeError { throw encodeError }
    }
}

private struct FixedSizeJSONIoValue: JSONIoValue {
    let jsonBytes: [UInt8]

    init(exactLength: Int) {
        let prefix = Array("\"".utf8)
        let suffix = Array("\"".utf8)
        let bodyCount = max(0, exactLength - prefix.count - suffix.count)
        self.jsonBytes = prefix + Array(repeating: UInt8(ascii: "x"), count: bodyCount) + suffix
    }

    init(ioJSON value: borrowing JSONValueView) throws(IoValueError) {
        var copied: [UInt8]?
        _ = value.withString { slice in
            copied = slice.ownedBytes()
        }
        guard let copied else { throw .invalidValue }
        self.jsonBytes = copied
    }

    borrowing func encodeIoJSON(into output: inout IoJSONOutput) throws(IoValueError) {
        var encodeError: IoValueError?
        jsonBytes.withUnsafeBufferPointer { buffer in
            guard let base = buffer.baseAddress else { return }
            do throws(IoValueError) {
                try output.writeRaw(ByteSlice(bytes: base, length: buffer.count))
            } catch {
                encodeError = error
            }
        }
        if let encodeError { throw encodeError }
    }
}

nonisolated(unsafe) private var framedBinaryActorDeliveries: [[UInt8]] = []

@StaticIoActor(FixedSizeBinaryIoValue.self)
private enum FramedBinaryActor {
    static func receive(
        context: UInt32,
        value: borrowing FixedSizeBinaryIoValue,
        delivery: borrowing IoDeliveryContext
    ) {
        _ = context
        _ = delivery
        framedBinaryActorDeliveries.append(value.bytes)
    }
}

@Suite("Static framed runtime", LargeStack(), .serialized)
struct StaticFramedRuntimeTests {
    private static let registryUUID: StaticString = "00000000-0000-4000-8000-000000000001"
    private static let sourceUUID: StaticString = "00000000-0000-4000-8000-000000000011"
    private static let actorUUID: StaticString = "00000000-0000-4000-8000-000000000021"

    @Test("capacity validation rejects invalid frame and IO value bounds")
    func capacityValidation() {
        do {
            _ = try StaticFramedRuntimeDefinition<8_388_609, 512>(registryID: framedID(Self.registryUUID))
            Issue.record("frameCapacity above supported maximum was accepted")
        } catch .capacity(let error) {
            #expect(error.reason == .exceedsMaximum)
            #expect(error.parameter.description == "frameCapacity")
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        do {
            _ = try StaticFramedRuntimeDefinition<256, 512>(registryID: framedID(Self.registryUUID))
            Issue.record("ioValueCapacity above frameCapacity was accepted")
        } catch .capacity(let error) {
            #expect(error.reason == .exceedsMaximum)
            #expect(error.parameter.description == "ioValueCapacity")
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        do {
            _ = try StaticFramedRuntimeDefinition<8056, 2049>(registryID: framedID(Self.registryUUID))
            Issue.record("ioValueCapacity above WireBufferConfig.maxPayloadSize was accepted")
        } catch .capacity(let error) {
            #expect(error.reason == .exceedsMaximum)
            #expect(error.parameter.description == "ioValueCapacity")
        } catch {
            Issue.record("unexpected error: \(error)")
        }

        do {
            _ = try StaticFramedRuntime<2, 8056, 512>(
                registryID: framedID(Self.registryUUID),
                maximumObjects: 3
            )
            Issue.record("maximumObjects above capacity was accepted")
        } catch {
            #expect(error.reason == .exceedsMaximum)
            #expect(error.parameter.description == "maximumObjects")
        }

        do {
            _ = try StaticFramedRuntime<2, 8056, 512>(
                registryID: framedID(Self.registryUUID),
                maximumPendingCorrelations: -1
            )
            Issue.record("negative maximumPendingCorrelations was accepted")
        } catch {
            #expect(error.reason == .negativeCapacity)
            #expect(error.parameter.description == "maximumPendingCorrelations")
        }

        do {
            _ = try StaticFramedRuntimeDefinition<8056, 512>(
                registryID: framedID(Self.registryUUID),
                wireCodec: WireCodec(profile: .coaty3JSON),
                presencePolicy: .enabled
            )
            Issue.record("presence on coaty/3 was accepted")
        } catch .presence(let reason) {
            #expect(reason == .unsupportedWireProfile)
        } catch {
            Issue.record("unexpected error: \(error)")
        }
    }

    @Test("Without a classifier only StaticRuntime treats its compatibility route as external")
    func shortInitializerRouteClassification() throws {
        let topic = "coaty/3/test/ASC:context/\(Self.sourceUUID)"
        let associate = #"{"ioSourceId":"\#(Self.sourceUUID)","ioActorId":"\#(Self.registryUUID)","associatingRoute":"external/wire-compat-v1/io-external-1","isExternalRoute":true}"#
        var framed = try StaticFramedRuntime<2, 512, 512>(registryID: framedID(Self.registryUUID))
        var legacy = try StaticRuntime<2, 512>(registryID: framedID(Self.registryUUID))

        let framedOutcome = withStaticInbound(topic: topic, payload: associate) { topic, payload in
            framed.receive(topic: topic, payload: payload, nowMS: 1)
        }
        let legacyOutcome = withStaticInbound(topic: topic, payload: associate) { topic, payload in
            legacy.receive(topic: topic, payload: payload, nowMS: 1)
        }

        #expect(framedOutcome == .rejected(.externalRouteMismatch))
        #expect(legacyOutcome == .accepted)
    }

    @Test("8,056-byte frames are accepted at limit and rejected atomically at 8,057 bytes across JSON and CBOR")
    func frameBoundaryExactAndOverLimit() throws {
        for profile in [WireProfile.coaty3JSON, .axoloty1CBOR] {
            var runtime = try StaticFramedRuntime<2, 8056, 512>(
                registryID: framedID(Self.registryUUID),
                wireCodec: WireCodec(profile: profile)
            )
            #expect(StaticFramedRuntime<2, 8056, 512>.maximumFrameBytes == 8056)
            #expect(StaticFramedRuntime<2, 8056, 512>.maximumIoValueBytes == 512)

            let exactFrame = try makeLargeAdvertisePayload(profile: profile, targetBytes: 8056)
            let overFrame = try makeLargeAdvertisePayload(profile: profile, targetBytes: 8057)
            #expect(exactFrame.count == 8056)
            #expect(overFrame.count == 8057)

            let prefix = profile == .coaty3JSON ? "coaty/3" : "axoloty/1"
            let inboundTopic = Array("\(prefix)/ns/ADV:CoatyObject/\(Self.sourceUUID)".utf8)

            // 1. Outbound exact 8,056-byte frame succeeds.
            let outboundAccepted = try exactFrame.withUnsafeBufferPointer { buffer in
                let op = try ProtocolLocalOperation(
                    capability: .channel,
                    sourceID: framedUUID(Self.registryUUID),
                    payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count),
                    operationName: framedSlice("telemetry")
                )
                return runtime.send(op, nowMS: 1)
            }
            #expect(outboundAccepted == .accepted)
            #expect(runtime.actionCount == 1)
            var publishedPayload: [UInt8]?
            _ = runtime.drain { action in
                if case .publish(let pub) = action.owned() { publishedPayload = pub.payload }
            }
            #expect(publishedPayload == exactFrame)

            // 2. Outbound 8,057-byte frame rejects atomically.
            let stateBeforeOutboundReject = runtime.state
            let outboundRejected = try overFrame.withUnsafeBufferPointer { buffer in
                let op = try ProtocolLocalOperation(
                    capability: .channel,
                    sourceID: framedUUID(Self.registryUUID),
                    payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count),
                    operationName: framedSlice("telemetry")
                )
                return runtime.send(op, nowMS: 2)
            }
            #expect(outboundRejected == .rejected(.capacityExceeded))
            #expect(runtime.state == stateBeforeOutboundReject)
            #expect(runtime.actionCount == 0)

            // 3. Inbound exact 8,056-byte Advertise frame succeeds and updates state.
            let inboundAccepted = inboundTopic.withUnsafeBufferPointer { topic in
                exactFrame.withUnsafeBufferPointer { payload in
                    runtime.receive(
                        topic: ByteSlice(bytes: topic.baseAddress!, length: topic.count),
                        payload: ByteSlice(bytes: payload.baseAddress!, length: payload.count),
                        nowMS: 3
                    )
                }
            }
            #expect(inboundAccepted == .accepted)
            #expect(runtime.state.activeObjects == 1)
            #expect(runtime.actionCount == 1)
            var deliveredPayload: [UInt8]?
            _ = runtime.drain { action in
                if case .deliver(let del) = action.owned() { deliveredPayload = del.payload }
            }
            #expect(deliveredPayload == exactFrame)

            // 4. Inbound 8,057-byte Advertise frame rejects atomically without mutating state or sink.
            let stateBeforeInboundReject = runtime.state
            let inboundRejected = inboundTopic.withUnsafeBufferPointer { topic in
                overFrame.withUnsafeBufferPointer { payload in
                    runtime.receive(
                        topic: ByteSlice(bytes: topic.baseAddress!, length: topic.count),
                        payload: ByteSlice(bytes: payload.baseAddress!, length: payload.count),
                        nowMS: 4
                    )
                }
            }
            #expect(inboundRejected == .rejected(.capacityExceeded))
            #expect(runtime.state == stateBeforeInboundReject)
            #expect(runtime.actionCount == 0)
        }
    }

    @Test("explicit lower WireCodec limit still constrains StaticFramedRuntime frame admission")
    func explicitCodecCapRespected() throws {
        var runtime = try StaticFramedRuntime<2, 8056, 512>(
            registryID: framedID(Self.registryUUID),
            wireCodec: WireCodec(profile: .coaty3JSON, maximumPayloadBytes: 2048)
        )
        let topic = Array("coaty/3/ns/CHN:ch/\(Self.sourceUUID)".utf8)
        let payload2048 = makePaddedJSONObject(exactLength: 2048)
        let payload2049 = makePaddedJSONObject(exactLength: 2049)

        let accepted = topic.withUnsafeBufferPointer { t in
            payload2048.withUnsafeBufferPointer { p in
                runtime.receive(
                    topic: ByteSlice(bytes: t.baseAddress!, length: t.count),
                    payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                    nowMS: 1
                )
            }
        }
        #expect(accepted == .accepted)
        _ = runtime.drain { _ in }

        let before = runtime.state
        let rejected = topic.withUnsafeBufferPointer { t in
            payload2049.withUnsafeBufferPointer { p in
                runtime.receive(
                    topic: ByteSlice(bytes: t.baseAddress!, length: t.count),
                    payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                    nowMS: 2
                )
            }
        }
        #expect(rejected == .rejected(.capacityExceeded))
        #expect(runtime.state == before)
        #expect(runtime.actionCount == 0)
    }

    @Test("local IO endpoints and values enforce exact 512-byte capacity and reject 513 bytes atomically")
    func localIoValueExactAndOneByteOver() throws {
        var runtime = try StaticFramedRuntime<2, 8056, 512>(
            registryID: framedID(Self.registryUUID)
        )

        // Probe exact encoded length of normalized IoSourceMetadata.
        let baseMetaJSON = #"{"objectId":"00000000-0000-4000-8000-000000000011","objectType":"coaty.IoSource","coreType":"IoSource","name":"\#(String(repeating: "a", count: 10))","valueType":"com.example.bin"}"#
        let baseMetaBytes = Array(baseMetaJSON.utf8)
        let baseEncodedLength = try baseMetaBytes.withUnsafeBufferPointer { buffer throws -> Int in
            let obj = try Object<IoSourceMetadata>(decoding: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
            let def = try IoSourceEndpointDefinition(
                metadata: obj,
                representation: .binary,
                publication: .latest(atMostEveryMS: 50)
            )
            var length = 0
            def.withObjectBytes { length = $0.length }
            return length
        }

        let deltaExact = 512 - baseEncodedLength
        let exactMetaJSON = #"{"objectId":"00000000-0000-4000-8000-000000000011","objectType":"coaty.IoSource","coreType":"IoSource","name":"\#(String(repeating: "a", count: 10 + deltaExact))","valueType":"com.example.bin"}"#
        let overMetaJSON = #"{"objectId":"00000000-0000-4000-8000-000000000099","objectType":"coaty.IoSource","coreType":"IoSource","name":"\#(String(repeating: "a", count: 10 + deltaExact + 1))","valueType":"com.example.bin"}"#

        // 513-byte endpoint metadata rejects atomically before registering or emitting Advertise.
        let overMetaBytes = Array(overMetaJSON.utf8)
        _ = overMetaBytes.withUnsafeBufferPointer { buffer in
            #expect(throws: ProtocolError(.capacityExceeded)) {
                let overObject = try Object<IoSourceMetadata>(decoding: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
                _ = try runtime.registerIoSource(
                    metadata: overObject,
                    as: FixedSizeBinaryIoValue.self,
                    publication: .latest(atMostEveryMS: 50)
                )
            }
        }
        #expect(runtime.state.activeObjects == 0)
        #expect(runtime.actionCount == 0)
        #expect(runtime.core.ioRegistry.firstFreeSlot() == 0)

        // Exact 512-byte endpoint metadata registers cleanly and emits 523-byte Advertise (> 512, <= 8056).
        let exactMetaBytes = Array(exactMetaJSON.utf8)
        let source: IoSource<FixedSizeBinaryIoValue> = try exactMetaBytes.withUnsafeBufferPointer { buffer throws in
            let exactObject = try Object<IoSourceMetadata>(decoding: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
            return try runtime.registerIoSource(
                metadata: exactObject,
                as: FixedSizeBinaryIoValue.self,
                publication: .latest(atMostEveryMS: 50)
            )
        }
        #expect(runtime.state.activeObjects == 1)
        var advertisePayloadLength = 0
        _ = runtime.drain { action in
            if case .publish(let pub) = action.owned() { advertisePayloadLength = pub.payload.count }
        }
        #expect(advertisePayloadLength == 512 + 11)

        // Register a local binary actor (slot 1).
        framedBinaryActorDeliveries.removeAll()
        let actorJSON: StaticString = #"{"objectId":"00000000-0000-4000-8000-000000000021","objectType":"coaty.IoActor","coreType":"IoActor","name":"framed-actor","valueType":"com.example.bin"}"#
        let actorObj = try Object<IoActorMetadata>(decoding: framedSlice(actorJSON))
        _ = try runtime.registerIoActor(
            metadata: actorObj,
            handler: StaticIoHandler(FramedBinaryActor.self, context: 7)
        )
        _ = runtime.drain { _ in }

        // Associate source -> actor.
        let ascRoute = Array("coaty/3/ns/ASC:ctx/\(Self.sourceUUID)".utf8)
        let ascPayload = Array(#"{"ioSourceId":"00000000-0000-4000-8000-000000000011","ioActorId":"00000000-0000-4000-8000-000000000021","associatingRoute":"coaty/io-framed"}"#.utf8)
        let ascOutcome = ascRoute.withUnsafeBufferPointer { t in
            ascPayload.withUnsafeBufferPointer { p in
                runtime.receive(
                    topic: ByteSlice(bytes: t.baseAddress!, length: t.count),
                    payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                    nowMS: 10
                )
            }
        }
        #expect(ascOutcome == .accepted)
        _ = runtime.drain { _ in }

        // Publish exact 512-byte local IO value -> .published.
        let exactValue = FixedSizeBinaryIoValue(bytes: Array(repeating: 0xAB, count: 512))
        let overValue = FixedSizeBinaryIoValue(bytes: Array(repeating: 0xCD, count: 513))
        #expect(runtime.publishIoValue(exactValue, from: source, nowMS: 100) == .published)
        var emittedBytes: [UInt8]?
        _ = runtime.drain { action in
            if case .publish(let pub) = action.owned() { emittedBytes = pub.payload }
        }
        #expect(emittedBytes == exactValue.bytes)

        // While throttled (< 50 ms), queue a 512-byte latest replacement.
        let queuedValue = FixedSizeBinaryIoValue(bytes: Array(repeating: 0xEF, count: 512))
        #expect(runtime.publishIoValue(queuedValue, from: source, nowMS: 110) == .queuedLatest)

        // Attempt 513-byte replacement -> rejected atomically, keeping queued 512-byte value intact!
        let stateBeforeOverflow = runtime.state
        #expect(runtime.publishIoValue(overValue, from: source, nowMS: 120) == .rejected(.capacityExceeded))
        #expect(runtime.state == stateBeforeOverflow)
        #expect(runtime.actionCount == 0)

        // Flush at 150 ms emits the intact 512-byte queued value.
        #expect(runtime.flushIo(nowMS: 150) == 1)
        var flushedBytes: [UInt8]?
        _ = runtime.drain { action in
            if case .publish(let pub) = action.owned() { flushedBytes = pub.payload }
        }
        #expect(flushedBytes == queuedValue.bytes)

        // Inbound IOV at 512 bytes invokes StaticIoActor; 513 bytes is frame-admitted but skipped for actor.
        let iovTopic = Array("coaty/3/ns/IOV/\(Self.sourceUUID)".utf8)
        let exactInbound = Array(repeating: UInt8(0x55), count: 512)
        let overInbound = Array(repeating: UInt8(0x66), count: 513)

        #expect(iovTopic.withUnsafeBufferPointer { t in
            exactInbound.withUnsafeBufferPointer { p in
                runtime.receive(
                    topic: ByteSlice(bytes: t.baseAddress!, length: t.count),
                    payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                    nowMS: 200
                )
            }
        } == .accepted)
        _ = runtime.drain { _ in }
        #expect(framedBinaryActorDeliveries == [exactInbound])

        var drainedOverPayloadCount = 0
        #expect(iovTopic.withUnsafeBufferPointer { t in
            overInbound.withUnsafeBufferPointer { p in
                runtime.receive(
                    topic: ByteSlice(bytes: t.baseAddress!, length: t.count),
                    payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                    nowMS: 201
                )
            }
        } == .accepted)
        _ = runtime.drain { action in
            if case .deliver(let del) = action { drainedOverPayloadCount = del.payload.length }
        }
        #expect(drainedOverPayloadCount == 513)
        #expect(framedBinaryActorDeliveries == [exactInbound])
    }

    @Test("JSON local IO value enforces exact 512-byte capacity and rejects 513 bytes atomically")
    func jsonLocalIoValueBoundary() throws {
        var runtime = try StaticFramedRuntime<2, 8056, 512>(
            registryID: framedID(Self.registryUUID)
        )
        let sourceMeta = try Object<IoSourceMetadata>(
            decoding: framedSlice(#"{"objectId":"00000000-0000-4000-8000-000000000011","objectType":"coaty.IoSource","coreType":"IoSource","name":"json-src","valueType":"com.example.str"}"#)
        )
        let source = try runtime.registerIoSource(metadata: sourceMeta, as: FixedSizeJSONIoValue.self)
        _ = runtime.drain { _ in }

        let ascTopic = Array("coaty/3/ns/ASC:ctx/\(Self.sourceUUID)".utf8)
        let ascPayload = Array(#"{"ioSourceId":"00000000-0000-4000-8000-000000000011","ioActorId":"00000000-0000-4000-8000-000000000021","associatingRoute":"coaty/io-json"}"#.utf8)
        _ = ascTopic.withUnsafeBufferPointer { t in
            ascPayload.withUnsafeBufferPointer { p in
                runtime.receive(
                    topic: ByteSlice(bytes: t.baseAddress!, length: t.count),
                    payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                    nowMS: 1
                )
            }
        }
        _ = runtime.drain { _ in }

        let exactJSON = FixedSizeJSONIoValue(exactLength: 512)
        let overJSON = FixedSizeJSONIoValue(exactLength: 513)
        #expect(runtime.publishIoValue(exactJSON, from: source, nowMS: 2) == .published)
        _ = runtime.drain { _ in }

        let before = runtime.state
        #expect(runtime.publishIoValue(overJSON, from: source, nowMS: 3) == .rejected(.capacityExceeded))
        #expect(runtime.state == before)
        #expect(runtime.actionCount == 0)
    }

    @Test("MemoryLayout proves RAM savings vs monolithic <2, 8056> and <16, 8056> across dimensions")
    func storageFootprintAndDimensionAccounting() {
        let legacy2x512 = MemoryLayout<StaticRuntime<2, 512>>.size
        let legacy2x2048 = MemoryLayout<StaticRuntime<2, 2048>>.size
        let framed2x8056x512 = MemoryLayout<StaticFramedRuntime<2, 8056, 512>>.size
        let monolithic2x8056 = MemoryLayout<StaticRuntimeCore<2, 8056, 8056>>.size

        let legacy16x512 = MemoryLayout<StaticRuntime<16, 512>>.size
        let legacy16x2048 = MemoryLayout<StaticRuntime<16, 2048>>.size
        let framed16x8056x512 = MemoryLayout<StaticFramedRuntime<16, 8056, 512>>.size
        let monolithic16x8056 = MemoryLayout<StaticRuntimeCore<16, 8056, 8056>>.size

        // Per-dimension component sizes for <2, 8056, 512> and <16, 8056, 512>
        let processor2 = MemoryLayout<ProtocolProcessor<2>>.size
        let subscriptions2 = MemoryLayout<ProtocolSubscriptionRegistry<2>>.size
        let sink2x8056 = MemoryLayout<InlineOwnedActionStorage<2, 8056, 2, 1>>.size
        let ioRegistry2x512 = MemoryLayout<StaticIoEndpointRegistry<2, 512>>.size
        let ioRegistry2x8056 = MemoryLayout<StaticIoEndpointRegistry<2, 8056>>.size

        let processor16 = MemoryLayout<ProtocolProcessor<16>>.size
        let subscriptions16 = MemoryLayout<ProtocolSubscriptionRegistry<16>>.size
        let sink16x8056 = MemoryLayout<InlineOwnedActionStorage<16, 8056, 16, 1>>.size
        let ioRegistry16x512 = MemoryLayout<StaticIoEndpointRegistry<16, 512>>.size
        let ioRegistry16x8056 = MemoryLayout<StaticIoEndpointRegistry<16, 8056>>.size

        let saved2 = monolithic2x8056 - framed2x8056x512
        let saved16 = monolithic16x8056 - framed16x8056x512

        print(
            "static-framed-layout " + [
                "legacy2x512=\(legacy2x512)",
                "legacy2x2048=\(legacy2x2048)",
                "framed2x8056x512=\(framed2x8056x512)",
                "monolithic2x8056=\(monolithic2x8056)",
                "saved2=\(saved2)",
                "legacy16x512=\(legacy16x512)",
                "legacy16x2048=\(legacy16x2048)",
                "framed16x8056x512=\(framed16x8056x512)",
                "monolithic16x8056=\(monolithic16x8056)",
                "saved16=\(saved16)",
                "processor2=\(processor2)",
                "subscriptions2=\(subscriptions2)",
                "sink2x8056=\(sink2x8056)",
                "ioRegistry2x512=\(ioRegistry2x512)",
                "ioRegistry2x8056=\(ioRegistry2x8056)",
                "processor16=\(processor16)",
                "subscriptions16=\(subscriptions16)",
                "sink16x8056=\(sink16x8056)",
                "ioRegistry16x512=\(ioRegistry16x512)",
                "ioRegistry16x8056=\(ioRegistry16x8056)"
            ].joined(separator: " ")
        )

        // Monolithic <2, 8056> grows by 5 * (8056 - 512) = 37,720 bytes over <2, 512>.
        // Separated <2, 8056, 512> grows by only 1 * (8056 - 512) = 7,544 bytes (saves 30,176 bytes).
        #expect(monolithic2x8056 - legacy2x512 == 5 * (8056 - 512))
        #expect(framed2x8056x512 - legacy2x512 == (8056 - 512))
        #expect(saved2 == 4 * (8056 - 512))

        // For ESP32-C6 capacity = 16, monolithic <16, 8056> grows by 33 * 7,544 = 248,952 bytes.
        // Separated <16, 8056, 512> grows by only 7,544 bytes (saves 241,408 bytes),
        // and is smaller than legacy StaticRuntime<16, 2048>!
        #expect(monolithic16x8056 - legacy16x512 == 33 * (8056 - 512))
        #expect(framed16x8056x512 - legacy16x512 == (8056 - 512))
        #expect(saved16 == 32 * (8056 - 512))
        #expect(framed16x8056x512 < legacy16x2048)

        // Backward compatibility: StaticRuntime<capacity, payloadCapacity> matches StaticFramedRuntime<capacity, payloadCapacity, payloadCapacity>.
        #expect(MemoryLayout<StaticRuntime<2, 512>>.size == MemoryLayout<StaticFramedRuntime<2, 512, 512>>.size)
        #expect(MemoryLayout<StaticRuntime<16, 2048>>.size == MemoryLayout<StaticFramedRuntime<16, 2048, 2048>>.size)

        #expect(ioRegistry2x8056 - ioRegistry2x512 == 4 * (8056 - 512))
        #expect(ioRegistry16x8056 - ioRegistry16x512 == 32 * (8056 - 512))
    }

    #if os(Linux) && arch(x86_64)
    @Test("storage sizes match the values in docs/performance-budgets.md")
    func storageSizesMatchRecordedValues() {
        let sizes: [(type: String, size: Int, recorded: Int)] = [
            ("ProtocolProcessor<2>", MemoryLayout<ProtocolProcessor<2>>.size, 890),
            ("ProtocolProcessor<16>", MemoryLayout<ProtocolProcessor<16>>.size, 6_602),
            ("ProtocolSubscriptionRegistry<2>", MemoryLayout<ProtocolSubscriptionRegistry<2>>.size, 368),
            ("ProtocolSubscriptionRegistry<16>", MemoryLayout<ProtocolSubscriptionRegistry<16>>.size, 2_944),
            ("StaticIoEndpointRegistry<2, 512>", MemoryLayout<StaticIoEndpointRegistry<2, 512>>.size, 2_256),
            ("StaticIoEndpointRegistry<16, 512>", MemoryLayout<StaticIoEndpointRegistry<16, 512>>.size, 18_048),
            ("StaticRuntime<2, 512>", MemoryLayout<StaticRuntime<2, 512>>.size, 8_345),
            ("StaticRuntime<2, 2048>", MemoryLayout<StaticRuntime<2, 2048>>.size, 16_025),
            ("StaticRuntime<16, 512>", MemoryLayout<StaticRuntime<16, 512>>.size, 43_849),
            ("StaticRuntime<16, 2048>", MemoryLayout<StaticRuntime<16, 2048>>.size, 94_537)
        ]
        for entry in sizes {
            #expect(
                entry.size == entry.recorded,
                "\(entry.type) changed size. Update docs/performance-budgets.md in the same change."
            )
        }
    }
    #endif

    @Test("StaticRuntime<capacity, payloadCapacity> remains backward-compatible and capped at 2,048 bytes")
    func legacyStaticRuntimeBackwardCompatibility() throws {
        #expect(throws: ProtocolCapacityError.self) {
            _ = try StaticRuntime<2, 2049>(registryID: framedID(Self.registryUUID))
        }
        #expect(throws: ProtocolCapacityError.self) {
            _ = try StaticRuntimeDefinition<2049>(registryID: framedID(Self.registryUUID))
        }

        var legacy = try StaticRuntime<2, 512>(registryID: framedID(Self.registryUUID))
        var separated = try StaticFramedRuntime<2, 512, 512>(registryID: framedID(Self.registryUUID))
        let topic = Array("coaty/3/ns/CHN:ch/\(Self.sourceUUID)".utf8)
        let payload512 = makePaddedJSONObject(exactLength: 512)
        let payload513 = makePaddedJSONObject(exactLength: 513)

        let legacyAccepted = topic.withUnsafeBufferPointer { t in
            payload512.withUnsafeBufferPointer { p in
                legacy.receive(
                    topic: ByteSlice(bytes: t.baseAddress!, length: t.count),
                    payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                    nowMS: 1
                )
            }
        }
        let separatedAccepted = topic.withUnsafeBufferPointer { t in
            payload512.withUnsafeBufferPointer { p in
                separated.receive(
                    topic: ByteSlice(bytes: t.baseAddress!, length: t.count),
                    payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                    nowMS: 1
                )
            }
        }
        #expect(legacyAccepted == .accepted)
        #expect(separatedAccepted == .accepted)
        _ = legacy.drain { _ in }
        _ = separated.drain { _ in }

        let legacyRejected = topic.withUnsafeBufferPointer { t in
            payload513.withUnsafeBufferPointer { p in
                legacy.receive(
                    topic: ByteSlice(bytes: t.baseAddress!, length: t.count),
                    payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                    nowMS: 2
                )
            }
        }
        let separatedRejected = topic.withUnsafeBufferPointer { t in
            payload513.withUnsafeBufferPointer { p in
                separated.receive(
                    topic: ByteSlice(bytes: t.baseAddress!, length: t.count),
                    payload: ByteSlice(bytes: p.baseAddress!, length: p.count),
                    nowMS: 2
                )
            }
        }
        #expect(legacyRejected == .rejected(.capacityExceeded))
        #expect(separatedRejected == .rejected(.capacityExceeded))
    }
}

private func makePaddedJSONObject(exactLength: Int) -> [UInt8] {
    let prefix = Array(#"{"object":{}"#.utf8)
    let suffix = Array("}".utf8)
    let padding = max(0, exactLength - prefix.count - suffix.count)
    return prefix + Array(repeating: UInt8(ascii: " "), count: padding) + suffix
}

private func makeLargeAdvertisePayload(profile: WireProfile, targetBytes: Int) throws(WireEncodeError) -> [UInt8] {
    let codec = WireCodec(profile: profile, maximumPayloadBytes: targetBytes + 64)
    let probeStorage = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
    defer { probeStorage.deallocate() }

    func encode(textLength: Int) throws(WireEncodeError) -> [UInt8] {
        let objStorage = UnsafeMutablePointer<UInt8>.allocate(capacity: targetBytes + 64)
        defer { objStorage.deallocate() }
        var objWriter = codec.writer(buffer: objStorage, capacity: targetBytes + 64)
        try objWriter.beginObject()
        let text = Array(repeating: UInt8(ascii: "a"), count: textLength)
        try text.withUnsafeBufferPointer { buffer throws(WireEncodeError) in
            try objWriter.writeStringField(
                "name",
                ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            )
        }
        try objWriter.writeComma()
        try objWriter.writeStringField("coreType", framedSlice("CoatyObject"))
        try objWriter.writeComma()
        try objWriter.writeUUIDField("objectId", framedUUID("11111111-1111-4111-8111-111111111111"))
        try objWriter.writeComma()
        try objWriter.writeStringField("objectType", framedSlice("coaty.CoatyObject"))
        try objWriter.endObject()

        let outStorage = UnsafeMutablePointer<UInt8>.allocate(capacity: targetBytes + 64)
        defer { outStorage.deallocate() }
        var outWriter = codec.writer(buffer: outStorage, capacity: targetBytes + 64)
        try outWriter.beginObject()
        try outWriter.writeRawField("object", ByteSlice(bytes: objStorage, length: objWriter.position))
        try outWriter.endObject()
        return Array(UnsafeBufferPointer(start: outStorage, count: outWriter.position))
    }

    // Binary/linear probe for exact byte length (works for both JSON and CBOR).
    let base = try encode(textLength: 1)
    let delta = targetBytes - base.count
    var candidate = try encode(textLength: max(1, 1 + delta))
    if candidate.count != targetBytes {
        // CBOR length-prefix width can shift by 1 byte around 24/256/65536.
        for adjust in -4...4 {
            let trial = try encode(textLength: max(1, 1 + delta + adjust))
            if trial.count == targetBytes {
                candidate = trial
                break
            }
        }
    }
    return candidate
}
