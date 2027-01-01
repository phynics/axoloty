// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyStackTestSupport
import Testing
import AxolotyObjectModel
@_spi(AxolotyRuntimeAdapter) import AxolotyProtocol
@testable import AxolotyStaticRuntime
import AxolotyWire

private func typedIoID(_ literal: StaticString) -> ObjectID {
    ObjectID(bytes: ByteSlice(bytes: literal.utf8Start, length: literal.utf8CodeUnitCount))!
}

private func typedPayload(_ literal: StaticString) -> ByteSlice {
    ByteSlice(bytes: literal.utf8Start, length: literal.utf8CodeUnitCount)
}

private func typedSourceMetadata(_ literal: StaticString) throws -> Object<IoSourceMetadata> {
    try Object<IoSourceMetadata>(decoding: ByteSlice(bytes: literal.utf8Start, length: literal.utf8CodeUnitCount))
}

private func typedActorMetadata(_ literal: StaticString) throws -> Object<IoActorMetadata> {
    try Object<IoActorMetadata>(decoding: ByteSlice(bytes: literal.utf8Start, length: literal.utf8CodeUnitCount))
}

func withStaticInbound<R>(
    topic: String,
    payload: String,
    _ body: (ByteSlice, ByteSlice) -> R
) -> R {
    let topicBytes = Array(topic.utf8)
    let payloadBytes = Array(payload.utf8)
    return topicBytes.withUnsafeBufferPointer { topicBuffer in
        payloadBytes.withUnsafeBufferPointer { payloadBuffer in
            body(
                ByteSlice(bytes: topicBuffer.baseAddress!, length: topicBuffer.count),
                ByteSlice(bytes: payloadBuffer.baseAddress!, length: payloadBuffer.count)
            )
        }
    }
}

nonisolated(unsafe) private var typedIoReceipt: (UInt32, Bool, UInt32, UInt32, IoRouteKind)?

@StaticIoActor(Bool.self)
private enum TypedBoolHandler {
    static func receive(
        context: UInt32,
        value: borrowing Bool,
        delivery: borrowing IoDeliveryContext
    ) {
        typedIoReceipt = (
            context,
            value == true,
            delivery.receivedAtMS,
            delivery.associationGeneration,
            delivery.routeKind
        )
    }
}

nonisolated(unsafe) private var dynamicIoPayloads: [(UInt32, IoRouteKind, [UInt8])] = []

@StaticIoActor(DynamicIoValue.self)
private enum TypedDynamicHandler {
    static func receive(
        context: UInt32,
        value: borrowing DynamicIoValue,
        delivery: borrowing IoDeliveryContext
    ) {
        let routeKind = delivery.routeKind
        switch copy value {
        case .json(let bytes), .binary(let bytes):
            bytes.withBytes { slice in
                dynamicIoPayloads.append((context, routeKind, slice.ownedBytes()))
            }
        }
    }
}

@Suite("Static typed IO", LargeStack(), .serialized)
struct StaticTypedIoTests {
    private let sourceJSON: StaticString = #"{"objectId":"00000000-0000-4000-8000-000000000011","objectType":"coaty.IoSource","coreType":"IoSource","name":"typed-source","valueType":"com.example.bool"}"#
    private let actorJSON: StaticString = #"{"objectId":"00000000-0000-4000-8000-000000000021","objectType":"coaty.IoActor","coreType":"IoActor","name":"typed-actor","valueType":"com.example.bool"}"#

    private func expectAdvertise(_ runtime: inout StaticRuntimeESP32C6, golden: String) {
        var publication: OwnedProtocolPublication?
        let count = runtime.drain { action in
            if case .publish(let value) = action.owned() { publication = value }
        }
        #expect(count == 1)
        #expect(publication?.routingKey.capability == .advertise)
        #expect(publication?.routingKey.sourceID == runtime.registryID.uuid)
        #expect(publication?.payload == Array(golden.utf8))
    }

    @Test("axoloty/1 rejects static IO registration without changing runtime state")
    func cborRegistrationIsAtomic() throws(ProtocolCapacityError) {
        var runtime = try StaticRuntimeTiny(
            registryID: typedIoID("00000000-0000-4000-8000-000000000010"),
            wireCodec: WireCodec(profile: .axoloty1CBOR)
        )
        let state = runtime.state
        let generation = runtime.ioRegistry.generation(at: 0)
        let unsupported = ProtocolError(.unsupportedCapability)

        #expect(throws: unsupported) {
            _ = try runtime.registerIoSource(metadata: typedSourceMetadata(sourceJSON), as: Bool.self)
        }
        #expect(throws: unsupported) {
            _ = try runtime.registerDynamicIoSource(metadata: typedSourceMetadata(sourceJSON), representation: .json)
        }
        #expect(throws: unsupported) {
            _ = try runtime.registerIoActor(
                metadata: typedActorMetadata(actorJSON),
                handler: StaticIoHandler(TypedBoolHandler.self, context: 1)
            )
        }
        #expect(throws: unsupported) {
            _ = try runtime.registerDynamicIoActor(
                metadata: typedActorMetadata(actorJSON),
                representation: .binary,
                handler: StaticIoHandler(TypedDynamicHandler.self, context: 2)
            )
        }

        #expect(runtime.state == state)
        #expect(runtime.actionCount == 0)
        #expect(runtime.ioRegistry.firstFreeSlot() == 0)
        #expect(runtime.ioRegistry.generation(at: 0) == generation)
        #expect(runtime.ioRegistry.actor(at: 0) == nil)
    }

    @Test("axoloty/1 rejects registration before checking endpoint snapshot capacity")
    func cborRegistrationPrecedesSnapshot() throws(ProtocolCapacityError) {
        let definition = try StaticRuntimeDefinition<64>(
            registryID: typedIoID("00000000-0000-4000-8000-000000000010"),
            wireCodec: WireCodec(profile: .axoloty1CBOR)
        )
        var runtime = StaticRuntime<1, 64>(
            definition: definition,
            routeClassifier: ExactProtocolRouteClassifier(externalRoute: "external/static-none")
        )
        #expect(throws: ProtocolError(.unsupportedCapability)) {
            _ = try runtime.registerIoSource(metadata: typedSourceMetadata(sourceJSON), as: Bool.self)
        }
    }

    @Test("source registration uses the ordinary Advertise path")
    func sourceRegistration() throws {
        var runtime = try StaticRuntimeESP32C6(
            registryID: typedIoID("00000000-0000-4000-8000-000000000010")
        )
        let source = try runtime.registerIoSource(
            metadata: typedSourceMetadata(sourceJSON),
            as: Bool.self,
            publication: .latest(atMostEveryMS: 25)
        )

        #expect(source.id == typedIoID("00000000-0000-4000-8000-000000000011"))
        #expect(runtime.actionCount == 1)
        let golden = #"{"object":{"objectId":"00000000-0000-4000-8000-000000000011","objectType":"coaty.IoSource","coreType":"IoSource","name":"typed-source","valueType":"com.example.bool","updateStrategy":2,"updateRate":25}}"#
        expectAdvertise(&runtime, golden: golden)
        let sourceState = try runtime.ioAssociationState(of: source)
        #expect(sourceState.hasAssociations == false)
    }

    @Test("actor registration retains a macro entry and context")
    func actorRegistration() throws {
        var runtime = try StaticRuntimeESP32C6(
            registryID: typedIoID("00000000-0000-4000-8000-000000000020")
        )
        let actor = try runtime.registerIoActor(
            metadata: typedActorMetadata(actorJSON),
            handler: StaticIoHandler(TypedBoolHandler.self, context: 9),
            recommendedUpdateRateMS: 0
        )

        #expect(actor.id == typedIoID("00000000-0000-4000-8000-000000000021"))
        #expect(runtime.actionCount == 1)
        let golden = #"{"object":{"objectId":"00000000-0000-4000-8000-000000000021","objectType":"coaty.IoActor","coreType":"IoActor","name":"typed-actor","valueType":"com.example.bool","updateRate":0}}"#
        expectAdvertise(&runtime, golden: golden)
        let actorState = try runtime.ioAssociationState(of: actor)
        #expect(actorState.associationCount == 0)
    }

    @Test("foreign handles fail before publication state changes")
    func foreignHandle() throws {
        var first = try StaticRuntimeESP32C6(
            registryID: typedIoID("00000000-0000-4000-8000-000000000030")
        )
        let source = try first.registerIoSource(
            metadata: typedSourceMetadata(#"{"objectId":"00000000-0000-4000-8000-000000000031","objectType":"coaty.IoSource","coreType":"IoSource","name":"foreign-source","valueType":"com.example.bool"}"#),
            as: Bool.self
        )
        _ = first.drain { _ in }

        var second = try StaticRuntimeESP32C6(
            registryID: typedIoID("00000000-0000-4000-8000-000000000032")
        )
        #expect(second.publishIoValue(true, from: source, nowMS: 1) == .rejected(.invalidEndpoint))
        #expect(second.actionCount == 0)
    }

    @Test("tiny capacity commits one endpoint and rejects the next atomically")
    func tinyRegistrationIsAtomic() throws {
        var runtime = try StaticRuntimeTiny(
            registryID: typedIoID("00000000-0000-4000-8000-000000000040")
        )
        let source = try runtime.registerIoSource(
            metadata: typedSourceMetadata(#"{"objectId":"00000000-0000-4000-8000-000000000041","objectType":"coaty.IoSource","coreType":"IoSource","name":"tiny-source","valueType":"com.example.bool"}"#),
            as: Bool.self
        )
        #expect(source.id == typedIoID("00000000-0000-4000-8000-000000000041"))
        #expect(runtime.actionCount == 1)
        _ = runtime.drain { _ in }
        do {
            _ = try runtime.registerIoActor(
                metadata: typedActorMetadata(#"{"objectId":"00000000-0000-4000-8000-000000000042","objectType":"coaty.IoActor","coreType":"IoActor","name":"tiny-actor","valueType":"com.example.bool"}"#),
                handler: StaticIoHandler(TypedBoolHandler.self, context: 1)
            )
            Issue.record("second endpoint unexpectedly succeeded")
        } catch let error as ProtocolError {
            #expect(error.code == .capacityExceeded)
        } catch {
            Issue.record("unexpected registration error: \(error)")
        }
        #expect(runtime.actionCount == 0)
        #expect(runtime.state.activeObjects == 1)
    }

    @Test("registered actors receive typed IO values after association")
    func typedDelivery() throws {
        let sourceID = typedIoID("00000000-0000-4000-8000-000000000051")
        let actorID = typedIoID("00000000-0000-4000-8000-000000000052")
        var runtime = try StaticRuntimeESP32C6(
            registryID: typedIoID("00000000-0000-4000-8000-000000000050")
        )
        let source = try runtime.registerIoSource(
            metadata: typedSourceMetadata(#"{"objectId":"00000000-0000-4000-8000-000000000051","objectType":"coaty.IoSource","coreType":"IoSource","name":"delivery-source","valueType":"com.example.bool"}"#),
            as: Bool.self
        )
        _ = runtime.drain { _ in }
        _ = try runtime.registerIoActor(
            metadata: typedActorMetadata(#"{"objectId":"00000000-0000-4000-8000-000000000052","objectType":"coaty.IoActor","coreType":"IoActor","name":"delivery-actor","valueType":"com.example.bool"}"#),
            handler: StaticIoHandler(TypedBoolHandler.self, context: 17)
        )
        _ = runtime.drain { _ in }

        let associatePayload = #"{"ioSourceId":"00000000-0000-4000-8000-000000000051","ioActorId":"00000000-0000-4000-8000-000000000052","associatingRoute":"coaty/io-typed","updateRate":0}"#
        let associate = withStaticInbound(
            topic: "coaty/3/test/ASC:test-context/00000000-0000-4000-8000-000000000051",
            payload: associatePayload
        ) { topic, payload in
            runtime.receive(topic: topic, payload: payload, nowMS: 40)
        }
        #expect(associate == .accepted)
        _ = runtime.drain { _ in }
        #expect(try runtime.ioAssociationState(of: source).hasAssociations)
        let associationState = try runtime.ioAssociationState(of: source)
        var visitedGeneration: UInt32?
        #expect(try runtime.visitIoAssociationState(of: source, after: 0) { state in
            visitedGeneration = state.generation
        })
        #expect(visitedGeneration == associationState.generation)
        #expect(try runtime.visitIoAssociationState(of: source, after: associationState.generation) { _ in
            Issue.record("unchanged association generation was visited")
        } == false)

        let inbound = withStaticInbound(
            topic: "coaty/3/test/IOV/00000000-0000-4000-8000-000000000051",
            payload: "true"
        ) { topic, payload in
            runtime.receive(topic: topic, payload: payload, nowMS: 77)
        }
        #expect(inbound == .accepted)
        #expect(runtime.actionCount == 1)
        _ = runtime.drain { _ in }
        #expect(typedIoReceipt?.0 == 17)
        #expect(typedIoReceipt?.1 == true)
        #expect(typedIoReceipt?.2 == 77)
        #expect(typedIoReceipt?.4 == .coaty)
        #expect(typedIoReceipt?.3 == runtime.state.generation)
        #expect(source.id == sourceID)
        #expect(actorID != source.id)
    }

    @Test("external ingress uses the binding classifier and preserves the undrained actor delivery")
    func externalActorDelivery() {
        do {
            var runtime = try StaticRuntime<4, 512>(registryID: typedIoID("00000000-0000-4000-8000-000000000050"))
            _ = try runtime.registerIoActor(
                metadata: typedActorMetadata(actorJSON),
                handler: StaticIoHandler(TypedBoolHandler.self, context: 18)
            )
            runtime.drain { _ in }
            let classifier = ExactProtocolRouteClassifier(externalRoute: "external/a")
            let route = typedPayload("external/a")
            let topic: StaticString = "coaty/3/test/ASC:test-context/00000000-0000-4000-8000-000000000051"
            let payload = typedPayload(#"{"ioSourceId":"00000000-0000-4000-8000-000000000051","ioActorId":"00000000-0000-4000-8000-000000000021","associatingRoute":"external/a","isExternalRoute":true}"#)
            let view = TopicView(topicBytes: topic.utf8Start, length: topic.utf8CodeUnitCount)
            let frame = try BorrowedProtocolFrame(topic: view, payload: payload)
            let association = runtime.receive(frame, nowMS: 1, classifier: classifier)
            #expect(association == .accepted)
            runtime.drain { _ in }

            let before = runtime.state
            let value = typedPayload("true")
            #expect(runtime.receive(topic: route, payload: value, nowMS: 2) == .rejected(.malformedFrame))
            #expect(runtime.receive(externalRoute: route, payload: value, nowMS: 3) == .ignored)
            #expect(runtime.receive(externalRoute: .empty, payload: value, nowMS: 4, classifier: classifier) == .ignored)
            #expect(runtime.state == before)
            #expect(runtime.actionCount == 0)

            let accepted = withStaticInbound(topic: "external/a", payload: "true") { route, payload in
                runtime.receive(externalRoute: route, payload: payload, nowMS: 5, classifier: classifier)
            }
            #expect(accepted == .accepted)
            let after = runtime.state
            let busy = runtime.receive(externalRoute: route, payload: typedPayload("false"), nowMS: 6, classifier: classifier)
            #expect(busy == .rejected(.capacityExceeded))
            #expect(runtime.state == after)
            #expect(runtime.actionCount == 1)
            runtime.drain { _ in }
            #expect(typedIoReceipt?.0 == 18)
            #expect(typedIoReceipt?.1 == true)
            #expect(typedIoReceipt?.2 == 5)
            #expect(typedIoReceipt?.3 == after.generation)
            #expect(typedIoReceipt?.4 == .external)
        } catch {
            Issue.record(error)
        }
    }

    @Test("latest publication retains one replacement until flush")
    func latestPublicationAndFlush() throws {
        var runtime = try StaticRuntimeESP32C6(
            registryID: typedIoID("00000000-0000-4000-8000-000000000060")
        )
        let source = try runtime.registerIoSource(
            metadata: typedSourceMetadata(#"{"objectId":"00000000-0000-4000-8000-000000000061","objectType":"coaty.IoSource","coreType":"IoSource","name":"latest-source","valueType":"com.example.bool"}"#),
            as: Bool.self,
            publication: .latest(atMostEveryMS: 50)
        )
        _ = runtime.drain { _ in }
        _ = try runtime.registerIoActor(
            metadata: typedActorMetadata(#"{"objectId":"00000000-0000-4000-8000-000000000062","objectType":"coaty.IoActor","coreType":"IoActor","name":"latest-actor","valueType":"com.example.bool"}"#),
            handler: StaticIoHandler(TypedBoolHandler.self, context: 23)
        )
        _ = runtime.drain { _ in }
        let associatePayload = #"{"ioSourceId":"00000000-0000-4000-8000-000000000061","ioActorId":"00000000-0000-4000-8000-000000000062","associatingRoute":"coaty/io-latest"}"#
        #expect(withStaticInbound(
            topic: "coaty/3/test/ASC:test-context/00000000-0000-4000-8000-000000000061",
            payload: associatePayload
        ) { topic, payload in
            runtime.receive(topic: topic, payload: payload, nowMS: 1)
        } == .accepted)
        _ = runtime.drain { _ in }

        #expect(runtime.publishIoValue(true, from: source, nowMS: 100) == .published)
        #expect(runtime.publishIoValue(false, from: source, nowMS: 110) == .queuedLatest)
        #expect(runtime.publishIoValue(true, from: source, nowMS: 120) == .queuedLatest)
        _ = runtime.drain { _ in }
        #expect(runtime.flushIo(nowMS: 120) == 0)
        #expect(runtime.flushIo(nowMS: 150) == 1)
        var payload: [UInt8]?
        _ = runtime.drain { action in
            guard case .publish(let publication) = action.owned() else { return }
            #expect(publication.routingKey.sourceID == source.id.uuid)
            payload = publication.payload
        }
        #expect(payload == Array("true".utf8))
    }

    @Test("each flush sends the pending value of one source")
    func flushSendsOneValuePerCall() throws {
        var runtime = try StaticRuntimeESP32C6(
            registryID: typedIoID("00000000-0000-4000-8000-000000000060")
        )
        let first = try runtime.registerIoSource(
            metadata: typedSourceMetadata(#"{"objectId":"00000000-0000-4000-8000-000000000061","objectType":"coaty.IoSource","coreType":"IoSource","name":"first","valueType":"com.example.bool"}"#),
            as: Bool.self,
            publication: .latest(atMostEveryMS: 50)
        )
        _ = runtime.drain { _ in }
        let second = try runtime.registerIoSource(
            metadata: typedSourceMetadata(#"{"objectId":"00000000-0000-4000-8000-000000000063","objectType":"coaty.IoSource","coreType":"IoSource","name":"second","valueType":"com.example.bool"}"#),
            as: Bool.self,
            publication: .latest(atMostEveryMS: 50)
        )
        _ = runtime.drain { _ in }
        _ = try runtime.registerIoActor(
            metadata: typedActorMetadata(#"{"objectId":"00000000-0000-4000-8000-000000000062","objectType":"coaty.IoActor","coreType":"IoActor","name":"latest-actor","valueType":"com.example.bool"}"#),
            handler: StaticIoHandler(TypedBoolHandler.self, context: 23)
        )
        _ = runtime.drain { _ in }
        for source in ["61", "63"] {
            let id = "00000000-0000-4000-8000-0000000000\(source)"
            #expect(withStaticInbound(
                topic: "coaty/3/test/ASC:test-context/\(id)",
                payload: #"{"ioSourceId":"\#(id)","ioActorId":"00000000-0000-4000-8000-000000000062","associatingRoute":"coaty/io-\#(source)"}"#
            ) { topic, payload in
                runtime.receive(topic: topic, payload: payload, nowMS: 1)
            } == .accepted)
            _ = runtime.drain { _ in }
        }
        for source in [first, second] {
            #expect(runtime.publishIoValue(true, from: source, nowMS: 100) == .published)
            _ = runtime.drain { _ in }
            #expect(runtime.publishIoValue(false, from: source, nowMS: 110) == .queuedLatest)
        }

        var sent: [UUID16] = []
        #expect(runtime.flushIo(nowMS: 150) == 1)
        // The first value is not drained yet, so the second one has to wait.
        #expect(runtime.flushIo(nowMS: 150) == 0)
        for expected in [1, 0] {
            _ = runtime.drain { action in
                guard case .publish(let publication) = action.owned() else { return }
                sent.append(publication.routingKey.sourceID)
            }
            #expect(runtime.flushIo(nowMS: 150) == expected)
        }
        #expect(sent == [first.id.uuid, second.id.uuid])
    }

    @Test("dynamic registration fixes representation before publication")
    func dynamicRepresentationMismatch() throws {
        var runtime = try StaticRuntimeESP32C6(
            registryID: typedIoID("00000000-0000-4000-8000-000000000070")
        )
        let source = try runtime.registerDynamicIoSource(
            metadata: typedSourceMetadata(#"{"objectId":"00000000-0000-4000-8000-000000000071","objectType":"coaty.IoSource","coreType":"IoSource","name":"dynamic-source","valueType":"com.example.dynamic"}"#),
            representation: .json
        )
        _ = runtime.drain { _ in }
        _ = try runtime.registerDynamicIoActor(
            metadata: typedActorMetadata(#"{"objectId":"00000000-0000-4000-8000-000000000072","objectType":"coaty.IoActor","coreType":"IoActor","name":"dynamic-actor","valueType":"com.example.dynamic"}"#),
            representation: .binary,
            handler: StaticIoHandler(TypedDynamicHandler.self, context: 1)
        )
        _ = runtime.drain { _ in }
        let binaryBytes = try BoundedIoBytes<2048>(copying: typedPayload("AB"))
        #expect(
            runtime.publishIoValue(
                .binary(binaryBytes),
                from: source,
                nowMS: 1
            ) == .rejected(.malformedPayload)
        )
        let jsonBytes = try BoundedJSONValue<2048>(copying: typedPayload("true"))
        #expect(
            runtime.publishIoValue(
                .json(jsonBytes),
                from: source,
                nowMS: 1
            ) == .notAssociated
        )
    }

    @Test("reset clears transport state and explicit replay restores advertisements")
    func resetAndReplayAdvertisement() throws {
        var runtime = try StaticRuntimeESP32C6(
            registryID: typedIoID("00000000-0000-4000-8000-000000000080")
        )
        let source = try runtime.registerIoSource(
            metadata: typedSourceMetadata(#"{"objectId":"00000000-0000-4000-8000-000000000081","objectType":"coaty.IoSource","coreType":"IoSource","name":"replay-source","valueType":"com.example.bool"}"#),
            as: Bool.self
        )
        _ = runtime.drain { _ in }
        #expect(runtime.state.activeObjects == 1)
        runtime.resetTransport()
        #expect(runtime.actionCount == 0)
        #expect(runtime.state.activeObjects == 1)
        try runtime.replayIoAdvertisement(for: source)
        #expect(runtime.actionCount == 1)
        let owner = runtime.registryID.uuid
        _ = runtime.drain { action in
            guard case .publish(let publication) = action.owned() else {
                Issue.record("missing replayed source advertisement")
                return
            }
            #expect(publication.routingKey.sourceID == owner)
        }
        #expect(runtime.state.activeObjects == 1)
    }

    @Test("named static runtime capacities retain fixed ordered layouts")
    func runtimeCapacityLayouts() {
        let tiny = MemoryLayout<StaticRuntimeTiny>.size
        let embedded = MemoryLayout<StaticRuntimeESP32C6>.size
        let host = MemoryLayout<StaticRuntimeHostTest>.size
        #expect(tiny > 0)
        #expect(tiny < embedded)
        #expect(embedded < host)
        #expect(StaticRuntimeESP32C6.maximumPayloadBytes == 2 * 1024)
    }

    @Test("static raw actor receives all 17 JSON-start non-JSON payloads while JSON actor rejects malformed JSON and empty payloads reject")
    func staticRawVsJsonAndEmptyAdmission() throws {
        let profileSourceIDString = "00000000-0000-4000-8000-000000000091"
        let externalSourceIDString = "00000000-0000-4000-8000-000000000094"
        let rawActorIDString = "00000000-0000-4000-8000-000000000092"
        let jsonActorIDString = "00000000-0000-4000-8000-000000000093"
        let externalRoute = "external/wire-compat-v1/io-external-1"
        var runtime = StaticRuntimeESP32C6(
            definition: try StaticRuntimeDefinition(
                registryID: typedIoID("00000000-0000-4000-8000-000000000090")
            ),
            routeClassifier: ExactProtocolRouteClassifier(externalRoute: "external/wire-compat-v1/io-external-1")
        )
        _ = try runtime.registerDynamicIoActor(
            metadata: typedActorMetadata(#"{"objectId":"00000000-0000-4000-8000-000000000092","objectType":"coaty.IoActor","coreType":"IoActor","name":"raw-actor","valueType":"com.example.raw"}"#),
            representation: .binary,
            handler: StaticIoHandler(TypedDynamicHandler.self, context: 31)
        )
        _ = runtime.drain { _ in }
        _ = try runtime.registerIoActor(
            metadata: typedActorMetadata(#"{"objectId":"00000000-0000-4000-8000-000000000093","objectType":"coaty.IoActor","coreType":"IoActor","name":"json-actor","valueType":"com.example.bool"}"#),
            handler: StaticIoHandler(TypedBoolHandler.self, context: 32)
        )
        _ = runtime.drain { _ in }

        for (sourceID, actorID, route) in [
            (profileSourceIDString, rawActorIDString, "coaty/io-raw"),
            (profileSourceIDString, jsonActorIDString, "coaty/io-json"),
            (externalSourceIDString, rawActorIDString, externalRoute),
        ] {
            let associatePayload = #"{"ioSourceId":"\#(sourceID)","ioActorId":"\#(actorID)","associatingRoute":"\#(route)"}"#
            let associateOutcome = withStaticInbound(
                topic: "coaty/3/test/ASC:test-context/\(sourceID)",
                payload: associatePayload
            ) { topic, payload in
                runtime.receive(topic: topic, payload: payload, nowMS: 1)
            }
            #expect(associateOutcome == .accepted)
            _ = runtime.drain { _ in }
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

        dynamicIoPayloads.removeAll()
        typedIoReceipt = nil
        let profileTopic = Array("coaty/3/test/IOV/\(profileSourceIDString)".utf8)
        let externalBytes = Array(externalRoute.utf8)
        var nowMS: UInt32 = 10

        for raw in jsonStartPayloads {
            let profileOutcome = profileTopic.withUnsafeBufferPointer { topicBuffer in
                raw.withUnsafeBufferPointer { payloadBuffer in
                    runtime.receive(
                        topic: ByteSlice(bytes: topicBuffer.baseAddress!, length: topicBuffer.count),
                        payload: ByteSlice(bytes: payloadBuffer.baseAddress!, length: payloadBuffer.count),
                        nowMS: nowMS
                    )
                }
            }
            #expect(profileOutcome == .accepted)
            _ = runtime.drain { _ in }
            #expect(dynamicIoPayloads.last?.0 == 31)
            #expect(dynamicIoPayloads.last?.1 == .coaty)
            #expect(dynamicIoPayloads.last?.2 == raw)
            #expect(typedIoReceipt == nil)

            let externalOutcome: ProtocolProcessOutcome = externalBytes.withUnsafeBufferPointer { routeBuffer in
                raw.withUnsafeBufferPointer { payloadBuffer in
                    let routeSlice = ByteSlice(bytes: routeBuffer.baseAddress!, length: routeBuffer.count)
                    let payloadSlice = ByteSlice(bytes: payloadBuffer.baseAddress!, length: payloadBuffer.count)
                    return runtime.receive(externalRoute: routeSlice, payload: payloadSlice, nowMS: nowMS &+ 1)
                }
            }
            #expect(externalOutcome == .accepted)
            _ = runtime.drain { _ in }
            #expect(dynamicIoPayloads.last?.0 == 31)
            #expect(dynamicIoPayloads.last?.1 == .external)
            #expect(dynamicIoPayloads.last?.2 == raw)
            #expect(typedIoReceipt == nil)
            nowMS &+= 2
        }

        // Valid JSON still reaches the JSON actor.
        let validJsonOutcome = withStaticInbound(
            topic: "coaty/3/test/IOV/\(profileSourceIDString)",
            payload: "true"
        ) { topic, payload in
            runtime.receive(topic: topic, payload: payload, nowMS: nowMS)
        }
        #expect(validJsonOutcome == .accepted)
        _ = runtime.drain { _ in }
        #expect(typedIoReceipt?.0 == 32)
        #expect(typedIoReceipt?.1 == true)

        // Zero-length raw payloads reject consistently across profile and external routes.
        typedIoReceipt = nil
        let beforeEmptyCount = dynamicIoPayloads.count
        let emptyProfileOutcome = profileTopic.withUnsafeBufferPointer { topicBuffer in
            runtime.receive(
                topic: ByteSlice(bytes: topicBuffer.baseAddress!, length: topicBuffer.count),
                payload: .empty,
                nowMS: nowMS &+ 1
            )
        }
        #expect(emptyProfileOutcome == .rejected(.malformedPayload))
        #expect(runtime.actionCount == 0)

        let emptyExternalOutcome: ProtocolProcessOutcome = externalBytes.withUnsafeBufferPointer { routeBuffer in
            let routeSlice = ByteSlice(bytes: routeBuffer.baseAddress!, length: routeBuffer.count)
            return runtime.receive(externalRoute: routeSlice, payload: .empty, nowMS: nowMS &+ 2)
        }
        #expect(emptyExternalOutcome == .rejected(.malformedPayload))
        #expect(runtime.actionCount == 0)
        #expect(dynamicIoPayloads.count == beforeEmptyCount)
        #expect(typedIoReceipt == nil)
    }
}
