// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import AxolotyStackTestSupport
import Testing
import AxolotyStaticRuntime
import AxolotyProtocol
import AxolotyObjectModel
import AxolotyWire

private func staticPayload(_ value: StaticString = "{}") -> ByteSlice {
    ByteSlice(bytes: value.utf8Start, length: value.utf8CodeUnitCount)
}

private func staticRegistryID(_ literal: StaticString = "00000000-0000-4000-8000-000000000001") -> ObjectID {
    ObjectID(bytes: staticPayload(literal))!
}

private func staticUUID(_ literal: StaticString) -> UUID16 {
    UUID16(parsing: staticPayload(literal))!
}

@Suite("Axoloty static runtime", LargeStack())
struct StaticRuntimeTests {
    @Test("selected payload capacity is enforced before sink mutation")
    func selectedPayloadCapacity() throws {
        let topicBytes = Array("coaty/3/ns/CHN:capacity/00000000-0000-4000-8000-000000000001".utf8)
        let envelope = Array(#"{"object":{}}"#.utf8)
        let acceptedPayload = envelope + Array(repeating: UInt8(ascii: " "), count: 64 - envelope.count)
        let rejectedPayload = acceptedPayload + [UInt8(ascii: " ")]
        var runtime = try StaticRuntime<1, 64>(registryID: staticRegistryID())

        topicBytes.withUnsafeBufferPointer { topic in
            acceptedPayload.withUnsafeBufferPointer { payload in
                let outcome = runtime.receive(
                    topic: ByteSlice(bytes: topic.baseAddress!, length: topic.count),
                    payload: ByteSlice(bytes: payload.baseAddress!, length: payload.count),
                    nowMS: 1
                )
                #expect(outcome == .accepted)
                #expect(runtime.actionCount == 1)
            }
        }
        runtime.drain { _ in }

        topicBytes.withUnsafeBufferPointer { topic in
            rejectedPayload.withUnsafeBufferPointer { payload in
                let outcome = runtime.receive(
                    topic: ByteSlice(bytes: topic.baseAddress!, length: topic.count),
                    payload: ByteSlice(bytes: payload.baseAddress!, length: payload.count),
                    nowMS: 2
                )
                #expect(outcome == .rejected(.capacityExceeded))
                #expect(runtime.actionCount == 0)
            }
        }
    }

    @Test("axoloty/1 CBOR selects the shared processor and preserves nested object bytes")
    func cborAdvertiseUsesSharedProcessor() throws {
        let codec = WireCodec(profile: .axoloty1CBOR)
        let objectStorage = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
        defer { objectStorage.deallocate() }
        var objectWriter = codec.writer(buffer: objectStorage, capacity: 256)
        try objectWriter.beginObject()
        try objectWriter.writeStringField("name", staticPayload("sensor"))
        try objectWriter.writeStringField("coreType", staticPayload("CoatyObject"))
        try objectWriter.writeUUIDField("objectId", staticUUID("11111111-1111-4111-8111-111111111111"))
        try objectWriter.writeStringField("objectType", staticPayload("com.example.Sensor"))
        try objectWriter.endObject()
        let objectLength = objectWriter.position

        let boundedObject = try BoundedCBORObject<256, 8>(decoding: ByteSlice(
            bytes: UnsafePointer(objectStorage),
            length: objectLength
        ))
        #expect(boundedObject.count == 4)

        let payloadStorage = UnsafeMutablePointer<UInt8>.allocate(capacity: 320)
        defer { payloadStorage.deallocate() }
        var payloadWriter = codec.writer(buffer: payloadStorage, capacity: 320)
        try payloadWriter.beginObject()
        try payloadWriter.writeRawField(
            "object",
            ByteSlice(bytes: UnsafePointer(objectStorage), length: objectLength)
        )
        try payloadWriter.endObject()

        var runtime = try StaticRuntime<2, 320>(
            registryID: staticRegistryID(),
            wireCodec: codec
        )
        let operation = try ProtocolLocalOperation(
            capability: .advertise,
            sourceID: staticUUID("00000000-0000-4000-8000-000000000001"),
            payload: ByteSlice(bytes: UnsafePointer(payloadStorage), length: payloadWriter.position)
        )
        let outcome = runtime.send(operation)
        #expect(outcome == .accepted)
        #expect(runtime.state.activeObjects == 1)
        #expect(runtime.actionCount == 2)
        #expect(runtime.drain { _ in } == 2)
    }

    @Test("CBOR Advertise, Channel, and Deadvertise cross a peer wire boundary")
    func cborLifecycleRoundTrip() throws(WireEncodeError) {
        let codec = WireCodec(profile: .axoloty1CBOR)
        var sender = try! StaticRuntime<4, 512>(registryID: staticRegistryID(), wireCodec: codec)
        var peer = try! StaticRuntime<4, 512>(registryID: staticRegistryID(), wireCodec: codec)
        let object = try cborTestObject()
        for capability: ProtocolCapability in [.advertise, .channel, .deadvertise] {
            let payload = try cborTestPayload(capability, object: object)
            payload.withUnsafeBufferPointer { buffer in
                let operation = try! ProtocolLocalOperation(
                    capability: capability,
                    sourceID: .zero,
                    payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count),
                    operationName: capability == .channel ? staticPayload("readings") : nil
                )
                #expect(sender.send(operation) == .accepted)
            }
            let publications = cborTestPublications(&sender)
            #expect(publications.count == (capability == .advertise ? 2 : 1))
            // Advertise emits core-type and object-type routes for one logical
            // event. Send its application-delivery route once to the peer.
            #expect(publications.filter(\.isApplicationDelivery).count == 1)
            for publication in publications where publication.isApplicationDelivery {
                #expect(publication.payload == payload)
                let deliveries = cborTestReceive(publication, into: &peer)
                #expect(deliveries.count == 1)
                #expect(deliveries.first?.payload == payload)
                #expect(deliveries.first?.routingKey.capability == capability)
                if capability == .channel {
                    #expect(deliveries.first?.deliveryKey == .channel(Array("readings".utf8)))
                }
            }
            let expectedObjects = capability == .deadvertise ? 0 : 1
            #expect(sender.state.activeObjects == expectedObjects)
            #expect(peer.state.activeObjects == expectedObjects)
        }
    }

    @Test("CBOR request and response round trips enforce correlation",
          arguments: [ProtocolCapability.discover, .update])
    func cborCorrelatedRoundTrip(_ request: ProtocolCapability) throws(WireEncodeError) {
        let codec = WireCodec(profile: .axoloty1CBOR)
        var caller = try! StaticRuntime<4, 512>(registryID: staticRegistryID(), wireCodec: codec)
        var peer = try! StaticRuntime<4, 512>(registryID: staticRegistryID(), wireCodec: codec)
        let correlation = staticUUID("22222222-2222-4222-8222-222222222222")
        let response: ProtocolCapability = request == .discover ? .resolve : .complete
        let object = try cborTestObject()
        let requestPayload = try cborTestPayload(request, object: object)
        requestPayload.withUnsafeBufferPointer { buffer in
            let operation = try! ProtocolLocalOperation(
                capability: request, sourceID: .zero, correlationID: correlation,
                payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count),
                requestTimeoutMS: 100
            )
            #expect(caller.send(operation, nowMS: 1) == .accepted)
        }
        let count = request == .update ? 2 : 1
        #expect(caller.state.pendingCorrelations == count)
        let requests = cborTestPublications(&caller)
        #expect(requests.count == count)
        #expect(Set(requests.compactMap { $0.routingKey.correlationID }).count == count)
        for publication in requests {
            #expect(publication.payload == requestPayload)
            let deliveries = cborTestReceive(publication, into: &peer)
            #expect(deliveries.count == 1)
            #expect(deliveries.first?.payload == requestPayload)
            #expect(deliveries.first?.routingKey.capability == request)
            #expect(deliveries.first?.routingKey.correlationID == publication.routingKey.correlationID)
        }
        let responsePayload = try cborTestPayload(response, object: object)
        // The peer emits a response with a wrong correlation first. The caller
        // must retain the pending request and produce no delivery.
        for responseID in [UUID16.zero, correlation] {
            responsePayload.withUnsafeBufferPointer { buffer in
                let operation = try! ProtocolLocalOperation(
                    capability: response, sourceID: staticRegistryID().uuid,
                    correlationID: responseID,
                    payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
                )
                #expect(peer.send(operation, nowMS: 2) == .accepted)
            }
            let responses = cborTestPublications(&peer)
            #expect(responses.count == 1)
            for publication in responses {
                #expect(publication.payload == responsePayload)
                let deliveries = cborTestReceive(
                    publication, into: &caller,
                    expected: responseID == correlation ? .accepted : .rejected(.correlationMismatch)
                )
                #expect(deliveries.count == (responseID == correlation ? 1 : 0))
                if responseID == correlation {
                    #expect(deliveries.first?.payload == responsePayload)
                    #expect(deliveries.first?.deliveryKey == .correlated(response, correlation))
                }
            }
            #expect(caller.state.pendingCorrelations == count)
        }
        for publication in requests {
            let id = publication.routingKey.correlationID!
            responsePayload.withUnsafeBufferPointer { buffer in
                let bytes = ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
                let reply: ProtocolLocalOperation = response == .complete
                    ? .complete(sourceID: staticRegistryID().uuid, correlationID: id, payload: bytes)
                    : .resolve(sourceID: staticRegistryID().uuid, correlationID: id, payload: bytes)
                #expect(peer.send(reply) == .accepted)
            }
            for reply in cborTestPublications(&peer) {
                let deliveries = cborTestReceive(reply, into: &caller)
                #expect(deliveries.first?.deliveryKey == .correlated(response, correlation))
                #expect(deliveries.first?.routingKey.correlationID == id)
            }
        }
        let cancelled = caller.cancel(correlationID: correlation)
        #expect(cancelled)
        #expect(caller.state.pendingCorrelations == 0)
    }

    @Test("owning sink rolls back a partially appended action batch")
    func owningSinkRollsBackPartialBatch() throws {
        let source = UUID16(parsing: "00000000-0000-4000-8000-000000000001")!
        let actors = [
            "00000000-0000-4000-8000-000000000002",
            "00000000-0000-4000-8000-000000000003",
            "00000000-0000-4000-8000-000000000004",
            "00000000-0000-4000-8000-000000000005",
            "00000000-0000-4000-8000-000000000006",
            "00000000-0000-4000-8000-000000000007",
            "00000000-0000-4000-8000-000000000008",
            "00000000-0000-4000-8000-000000000009",
            "00000000-0000-4000-8000-00000000000a"
        ]
        var runtime = try StaticRuntime<16, 2048>(registryID: staticRegistryID())

        let metadata = staticPayload(#"{"object":{"objectId":"00000000-0000-4000-8000-000000000001","coreType":"IoSource","objectType":"coaty.IoSource","name":"source"}}"#)
        #expect(runtime.send(.advertise(sourceID: source, payload: metadata)) == .accepted)
        runtime.drain { _ in }
        for (index, actorLiteral) in actors.enumerated() {
            let route = "coaty/" + String(repeating: "r", count: 240) + String(index)
            let payload = Array("{\"ioSourceId\":\"00000000-0000-4000-8000-000000000001\",\"ioActorId\":\"\(actorLiteral)\",\"associatingRoute\":\"\(route)\"}".utf8)
            let result = payload.withUnsafeBufferPointer { buffer in
                let operation = try! ProtocolLocalOperation(
                    capability: .associate,
                    sourceID: source,
                    payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
,
                    operationName: staticPayload("test-associate")
                )
                return runtime.send(operation)
            }
            #expect(result == .accepted)
            _ = runtime.drain { _ in }
        }

        let operation = try ProtocolLocalOperation(
            capability: .ioValue,
            sourceID: source,
            payload: staticPayload()
        )
        let stateBeforeRejection = runtime.state
        #expect(runtime.send(operation) == .rejected(.capacityExceeded))
        #expect(runtime.actionCount == 0)
        #expect(runtime.state == stateBeforeRejection)
        #expect(runtime.send(operation) == .rejected(.capacityExceeded))
        #expect(runtime.actionCount == 0)
        #expect(runtime.state == stateBeforeRejection)
    }

    @Test("invalid caller capacities return typed errors")
    func invalidCallerCapacities() {
        do {
            _ = try StaticRuntime<16, 2048>(
                registryID: staticRegistryID(),
                maximumObjects: -1
            )
            Issue.record("negative maximumObjects was accepted")
        } catch {
            #expect(error.reason == .negativeCapacity)
            #expect(error.parameter.description == "maximumObjects")
        }

        do {
            _ = try StaticRuntime<16, 2048>(
                registryID: staticRegistryID(),
                maximumObjects: 17
            )
            Issue.record("maximumObjects above storage capacity was accepted")
        } catch {
            #expect(error.reason == .exceedsMaximum)
            #expect(error.parameter.description == "maximumObjects")
        }

        do {
            _ = try StaticRuntime<16, 2048>(
                registryID: staticRegistryID(),
                maximumPendingCorrelations: -1
            )
            Issue.record("negative maximumPendingCorrelations was accepted")
        } catch {
            #expect(error.reason == .negativeCapacity)
            #expect(error.parameter.description == "maximumPendingCorrelations")
        }

        do {
            _ = try StaticRuntime<16, 2048>(
                registryID: staticRegistryID(),
                maximumPendingCorrelations: 17
            )
            Issue.record("maximumPendingCorrelations above storage capacity was accepted")
        } catch {
            #expect(error.reason == .exceedsMaximum)
            #expect(error.parameter.description == "maximumPendingCorrelations")
        }
    }

    @Test("invalid definition payload capacity returns a typed error")
    func invalidDefinitionPayloadCapacity() {
        do {
            _ = try StaticRuntimeDefinition<2049>(registryID: staticRegistryID())
            Issue.record("payload capacity above the wire maximum was accepted")
        } catch {
            #expect(error.reason == .exceedsMaximum)
            #expect(error.parameter.description == "payloadCapacity")
        }
    }

    @Test("payload capacity changes inline runtime layout")
    func payloadCapacityChangesLayout() {
        #expect(MemoryLayout<StaticRuntime<16, 128>>.size < MemoryLayout<StaticRuntime<16, 512>>.size)
    }

    @Test("payload layout measurements cover supported static capacities")
    func payloadLayoutMeasurements() {
        print("static-runtime-layout " + [
            "1x64=\(MemoryLayout<StaticRuntime<1, 64>>.size)",
            "1x128=\(MemoryLayout<StaticRuntime<1, 128>>.size)",
            "1x256=\(MemoryLayout<StaticRuntime<1, 256>>.size)",
            "1x512=\(MemoryLayout<StaticRuntime<1, 512>>.size)",
            "1x2048=\(MemoryLayout<StaticRuntime<1, 2048>>.size)",
            "2x512=\(MemoryLayout<StaticRuntime<2, 512>>.size)",
            "16x64=\(MemoryLayout<StaticRuntime<16, 64>>.size)",
            "16x128=\(MemoryLayout<StaticRuntime<16, 128>>.size)",
            "16x256=\(MemoryLayout<StaticRuntime<16, 256>>.size)",
            "16x512=\(MemoryLayout<StaticRuntime<16, 512>>.size)",
            "16x2048=\(MemoryLayout<StaticRuntime<16, 2048>>.size)",
            "64x64=\(MemoryLayout<StaticRuntime<64, 64>>.size)",
            "64x128=\(MemoryLayout<StaticRuntime<64, 128>>.size)",
            "64x256=\(MemoryLayout<StaticRuntime<64, 256>>.size)",
            "64x512=\(MemoryLayout<StaticRuntime<64, 512>>.size)",
            "64x2048=\(MemoryLayout<StaticRuntime<64, 2048>>.size)"
        ].joined(separator: " "))
        #expect(MemoryLayout<StaticRuntime<1, 64>>.size < MemoryLayout<StaticRuntime<1, 512>>.size)
        #expect(MemoryLayout<StaticRuntime<16, 64>>.size < MemoryLayout<StaticRuntime<16, 512>>.size)
        #expect(MemoryLayout<StaticRuntime<64, 64>>.size < MemoryLayout<StaticRuntime<64, 512>>.size)
        #expect(MemoryLayout<StaticRuntime<16, 512>>.size < MemoryLayout<StaticRuntime<16, 2048>>.size)
    }

    @Test("definition defaults follow consuming runtime capacity")
    func definitionDefaultsFollowRuntimeCapacity() throws {
        let definition = try StaticRuntimeDefinition<2048>(registryID: staticRegistryID())
        #expect(definition.maximumObjects == nil)
        #expect(definition.maximumPendingCorrelations == nil)
        var runtime = StaticRuntime<1, 2048>(
            definition: definition,
            routeClassifier: ExactProtocolRouteClassifier(externalRoute: "external/wire-compat-v1/io-external-1")
        )
        let first = try ProtocolLocalOperation(
            capability: .discover,
            sourceID: .zero,
            correlationID: staticUUID("00000000-0000-4000-8000-000000000011"),
            payload: staticPayload(),
            requestTimeoutMS: 100
        )
        let second = try ProtocolLocalOperation(
            capability: .discover,
            sourceID: .zero,
            correlationID: staticUUID("00000000-0000-4000-8000-000000000012"),
            payload: staticPayload(),
            requestTimeoutMS: 100
        )
        #expect(runtime.send(first, nowMS: 1) == .accepted)
        #expect(runtime.drain { _ in } == 1)
        #expect(runtime.send(second, nowMS: 2) == .rejected(.capacityExceeded))
        #expect(runtime.state.pendingCorrelations == 1)
    }

    @Test("definition preserves reduced protocol limits")
    func definitionPreservesReducedProtocolLimits() throws {
        let definition = try StaticRuntimeDefinition<2048>(
            registryID: staticRegistryID(),
            maximumObjects: 1,
            maximumPendingCorrelations: 1
        )
        var runtime = StaticRuntime<4, 2048>(
            definition: definition,
            routeClassifier: ExactProtocolRouteClassifier(externalRoute: "external/wire-compat-v1/io-external-1")
        )
        let firstRequest = try ProtocolLocalOperation(
            capability: .discover,
            sourceID: .zero,
            correlationID: staticUUID("00000000-0000-4000-8000-000000000021"),
            payload: staticPayload(),
            requestTimeoutMS: 100
        )
        let secondRequest = try ProtocolLocalOperation(
            capability: .discover,
            sourceID: .zero,
            correlationID: staticUUID("00000000-0000-4000-8000-000000000022"),
            payload: staticPayload(),
            requestTimeoutMS: 100
        )
        #expect(runtime.send(firstRequest, nowMS: 1) == .accepted)
        #expect(runtime.drain { _ in } == 1)
        #expect(runtime.send(secondRequest, nowMS: 2) == .rejected(.capacityExceeded))
        #expect(runtime.state.pendingCorrelations == 1)

        let firstPayload: StaticString = #"{"object":{"objectId":"11111111-1111-4111-8111-111111111111","coreType":"CoatyObject","objectType":"test.Object","name":"first"}}"#
        let secondPayload: StaticString = #"{"object":{"objectId":"22222222-2222-4222-8222-222222222222","coreType":"CoatyObject","objectType":"test.Object","name":"second"}}"#
        #expect(runtime.receive(
            topic: staticPayload("coaty/3/ns/ADV:CoatyObject/11111111-1111-4111-8111-111111111111"),
            payload: staticPayload(firstPayload),
            nowMS: 3
        ) == .accepted)
        #expect(runtime.drain { _ in } == 1)
        #expect(runtime.receive(
            topic: staticPayload("coaty/3/ns/ADV:CoatyObject/22222222-2222-4222-8222-222222222222"),
            payload: staticPayload(secondPayload),
            nowMS: 4
        ) == .accepted)
        #expect(runtime.drain { _ in } == 1)
        #expect(runtime.state.activeObjects == 1)
        var projection = ProtocolFixedStateSnapshot<4>()
        runtime.copyState(into: &projection)
        #expect(projection.activeObjectIDs[0] == staticUUID("11111111-1111-4111-8111-111111111111"))
    }

    @Test("one shared fixed processor sends and drains synchronously")
    func sendAndDrain() throws {
        let source = UUID16.zero
        let operation = try ProtocolLocalOperation(
            capability: .discover,
            sourceID: source,
            correlationID: source,
            payload: staticPayload(),
            requestTimeoutMS: 100
        )
        var runtime = try AxolotyStaticRuntime(registryID: staticRegistryID())
        #expect(runtime.send(operation, nowMS: 10) == .accepted)
        #expect(runtime.actionCount == 1)
        var drained = 0
        let count = runtime.drain { action in
            if case .publish = action { drained += 1 }
        }
        #expect(count == 1)
        #expect(drained == 1)
        #expect(runtime.actionCount == 0)
        #expect(runtime.state.pendingCorrelations == 1)
    }

    @Test("wire publication variants produce one semantic delivery")
    func advertiseVariantsHaveOneSemanticDelivery() throws {
        let payload: StaticString = #"{"object":{"objectId":"11111111-1111-4111-8111-111111111111","coreType":"CoatyObject","objectType":"com.coaty.test.WireFixture","name":"wire-fixture"}}"#
        let operation = try ProtocolLocalOperation(
            capability: .advertise,
            sourceID: .zero,
            payload: staticPayload(payload)
        )
        var runtime = try AxolotyStaticRuntime(registryID: staticRegistryID())
        #expect(runtime.send(operation) == .accepted)
        #expect(runtime.actionCount == 2)
        var publications = 0
        var semanticDeliveries = 0
        #expect(runtime.drain { action in
            guard case .publish(let publication) = action else { return }
            publications += 1
            semanticDeliveries += publication.isApplicationDelivery ? 1 : 0
        } == 2)
        #expect(publications == 2)
        #expect(semanticDeliveries == 1)
    }

    @Test("Channel identifiers are mandatory at the shared boundary")
    func channelRejectsMissingIdentifier() {
        #expect(throws: ProtocolError.self) {
            _ = try ProtocolLocalOperation(
                capability: .channel,
                sourceID: .zero,
                payload: staticPayload()
            )
        }
    }

    @Test("static outbound Channel preserves one validated identifier")
    func channelUsesValidatedIdentifier() throws {
        let identifier: StaticString = "wire-fixture-channel"
        let identifierSlice = staticPayload(identifier)
        let operation = try ProtocolLocalOperation(
            capability: .channel,
            sourceID: .zero,
            payload: staticPayload(#"{"privateData":{"sequence":7}}"#),
            operationName: identifierSlice
        )
        var runtime = try AxolotyStaticRuntime(registryID: staticRegistryID())
        #expect(runtime.send(operation) == .accepted)
        var copiedFilter: [UInt8]?
        var copiedKind: ProtocolEventTypeFilterKind?
        _ = runtime.drain { action in
            guard case .publish(let publication) = action.owned(),
                  case .profile(let filter, let kind) = publication.target else { return }
            copiedFilter = filter
            copiedKind = kind
        }
        #expect(copiedFilter == Array("wire-fixture-channel".utf8))
        #expect(copiedKind == .direct)
    }

    @Test("shared Channel boundary rejects invalid topic levels", arguments: [
        "", "bad/channel", "bad#channel", "bad+channel", "bad\0channel",
        String(repeating: "a", count: 129)
    ])
    func channelRejectsInvalidIdentifier(_ identifier: String) {
        var storage = Array(identifier.utf8)
        let length = storage.count
        storage.append(0x41)
        _ = storage.withUnsafeBufferPointer { buffer in
            #expect(throws: ProtocolError.self) {
                _ = try ProtocolLocalOperation(
                    capability: .channel,
                    sourceID: .zero,
                    payload: staticPayload(),
                    operationName: ByteSlice(bytes: buffer.baseAddress!, length: length)
                )
            }
        }
    }

    @Test("shared Call boundary rejects an invalid optional operation filter")
    func callRejectsInvalidOperationFilter() throws {
        let invalid: StaticString = "bad/operation"
        let invalidSlice = staticPayload(invalid)
        #expect(throws: ProtocolError.self) {
            _ = try ProtocolLocalOperation(
                capability: .call,
                sourceID: .zero,
                correlationID: .zero,
                payload: staticPayload(),
                operationName: invalidSlice
            )
        }

        let direct = ProtocolLocalOperation.call(
            sourceID: .zero,
            correlationID: .zero,
            payload: staticPayload(),
            requestTimeoutMS: 100,
            operationName: invalidSlice
        )
        var runtime = try AxolotyStaticRuntime(registryID: staticRegistryID())
        #expect(runtime.send(direct) == .rejected(.malformedFrame))
        #expect(runtime.actionCount == 0)
        #expect(runtime.state.pendingCorrelations == 0)
    }

    @Test("cancel and reset clear pending transport state")
    func cancelAndReset() throws {
        let source = UUID16.zero
        let operation = try ProtocolLocalOperation(
            capability: .call,
            sourceID: source,
            correlationID: source,
            payload: staticPayload(),
            requestTimeoutMS: 100
,
            operationName: staticPayload("test-call")
        )
        var runtime = try AxolotyStaticRuntime(registryID: staticRegistryID())
        #expect(runtime.send(operation, nowMS: 10) == .accepted)
        let cancelled = runtime.cancel(correlationID: source)
        #expect(cancelled)
        #expect(runtime.state.pendingCorrelations == 0)
        runtime.resetTransport()
        #expect(runtime.state.activeAssociations == 0)
        #expect(runtime.state.pendingCorrelations == 0)
    }

    @Test("one-slot StaticRuntime<1, 2048> accepts canonical Advertise and rejects two-publication Advertise atomically")
    func tinyPresetRejectsTwoPublicationAdvertiseAtomically() throws {
        var runtime = try StaticRuntime<1, 2048>(registryID: staticRegistryID())
        let source = staticUUID("00000000-0000-4000-8000-000000000001")

        let nonCanonicalPayloads = [
            Array(#"{"object":{"objectId":"11111111-1111-4111-8111-111111111111","coreType":"IoSource","objectType":"com.example.Thermometer"}}"#.utf8),
            Array(#"{"object":{"objectId":"22222222-2222-4222-8222-222222222222","coreType":"CoatyObject","objectType":"com.example.Device"}}"#.utf8)
        ]
        for payload in nonCanonicalPayloads {
            let outcome = try payload.withUnsafeBufferPointer { buffer in
                let operation = try ProtocolLocalOperation(
                    capability: .advertise,
                    sourceID: source,
                    payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
                )
                return runtime.send(operation)
            }
            #expect(outcome == .rejected(.capacityExceeded))
            #expect(runtime.state.activeObjects == 0)
            #expect(runtime.actionCount == 0)
        }

        let canonicalPayload = Array(#"{"object":{"objectId":"33333333-3333-4333-8333-333333333333","coreType":"CoatyObject","objectType":"coaty.CoatyObject"}}"#.utf8)
        let canonicalOutcome = try canonicalPayload.withUnsafeBufferPointer { buffer in
            let operation = try ProtocolLocalOperation(
                capability: .advertise,
                sourceID: source,
                payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            )
            return runtime.send(operation)
        }
        #expect(canonicalOutcome == .accepted)
        #expect(runtime.state.activeObjects == 1)
        #expect(runtime.actionCount == 1)
        #expect(runtime.drain { _ in } == 1)
    }
}

// Build the payload with the production profile writer, then preserve those
// exact encoded bytes across the owning sink, topic builder, and peer parser.
private func cborTestObject() throws(WireEncodeError) -> [UInt8] {
    let storage = UnsafeMutablePointer<UInt8>.allocate(capacity: 512)
    defer { storage.deallocate() }
    var writer = WireCodec(profile: .axoloty1CBOR).writer(buffer: storage, capacity: 512)
    try writer.beginObject()
    try writer.writeStringField("name", staticPayload("sensor"))
    try writer.writeStringField("coreType", staticPayload("CoatyObject"))
    try writer.writeUUIDField("objectId", staticUUID("11111111-1111-4111-8111-111111111111"))
    try writer.writeStringField("objectType", staticPayload("com.example.Sensor"))
    try writer.endObject()
    return Array(UnsafeBufferPointer(start: storage, count: writer.position))
}

private func cborTestPayload(_ capability: ProtocolCapability, object: [UInt8]) throws(WireEncodeError) -> [UInt8] {
    let storage = UnsafeMutablePointer<UInt8>.allocate(capacity: 512)
    defer { storage.deallocate() }
    var writer = WireCodec(profile: .axoloty1CBOR).writer(buffer: storage, capacity: 512)
    try writer.beginObject()
    if capability == .deadvertise {
        // The bounded writer owns one container at a time. Encode nested
        // arrays separately, then splice them through the raw-field seam.
        let ids = UnsafeMutablePointer<UInt8>.allocate(capacity: 32)
        defer { ids.deallocate() }
        var array = WireCodec(profile: .axoloty1CBOR).writer(buffer: ids, capacity: 32)
        try array.beginArray()
        try array.writeUUIDValue(staticUUID("11111111-1111-4111-8111-111111111111"))
        try array.endArray()
        try writer.writeRawField("objectIds", ByteSlice(bytes: ids, length: array.position))
    } else if capability == .discover {
        try writer.writeStringField("externalId", staticPayload("sensor-1"))
    } else {
        try object.withUnsafeBufferPointer { buffer throws(WireEncodeError) in
            try writer.writeRawField("object", ByteSlice(bytes: buffer.baseAddress!, length: buffer.count))
        }
    }
    try writer.endObject()
    return Array(UnsafeBufferPointer(start: storage, count: writer.position))
}

private func cborTestPublications(_ runtime: inout StaticRuntime<4, 512>) -> [OwnedProtocolPublication] {
    var publications: [OwnedProtocolPublication] = []
    runtime.drain { action in
        if case .publish(let publication) = action { publications.append(publication.owned()) }
    }
    #expect(!publications.isEmpty)
    return publications
}

private func cborTestReceive(
    _ publication: OwnedProtocolPublication,
    into peer: inout StaticRuntime<4, 512>,
    expected: ProtocolProcessOutcome = .accepted
) -> [OwnedProtocolDelivery] {
    let storage = UnsafeMutablePointer<UInt8>.allocate(capacity: 256)
    defer { storage.deallocate() }
    var builder = TopicBuilder(buffer: storage, capacity: 256)
    try! builder.writePrefix(.axoloty1CBOR)
    try! builder.writeNamespace("cbor-test")
    guard case .profile(let filter, let kind) = publication.target else {
        Issue.record("Expected a profile publication")
        return []
    }
    if let filter {
        filter.withUnsafeBufferPointer { buffer in
            try! builder.writeEventType(
                publication.routingKey.capability.wireEventType,
                filter: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count),
                filterKind: kind == .objectType ? .objectType : .direct
            )
        }
    } else {
        try! builder.writeEventType(publication.routingKey.capability.wireEventType)
    }
    try! builder.writeSourceId(publication.routingKey.sourceID)
    if let correlation = publication.routingKey.correlationID { try! builder.writeCorrelationId(correlation) }
    publication.payload.withUnsafeBufferPointer { buffer in
        #expect(peer.receive(
            topic: builder.build(),
            payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count), nowMS: 3
        ) == expected)
    }
    var deliveries: [OwnedProtocolDelivery] = []
    peer.drain { action in
        if case .deliver(let delivery) = action { deliveries.append(delivery.owned()) }
    }
    return deliveries
}

private struct ReleaseRouteClassifier: ProtocolRouteClassifier {
    func classify(_ route: ByteSlice) -> ProtocolRouteClassification { .external }
}

extension StaticRuntimeTests {
    @Test("every preset drains a full table of distinct maximum-length external releases")
    func fullTableExternalReleases() throws(ProtocolCapacityError) {
        try exerciseRelease(StaticRuntimeTiny(registryID: staticRegistryID()))
        try exerciseRelease(StaticRuntimeESP32C6(registryID: staticRegistryID()))
        try exerciseRelease(StaticRuntimeHostTest(registryID: staticRegistryID()))
    }

    @Test("inbound withdrawal shares the maximum topic and payload across distinct route releases")
    func inboundExternalReleaseArenas() throws(ProtocolCapacityError) {
        var runtime = try StaticRuntimeESP32C6(registryID: staticRegistryID())
        let owner = "00000000-0000-4000-8000-000000000099"
        let actor = "00000000-0000-4000-8000-000000000002"
        let advertisement: StaticString = """
        {"object":{"objectId":"00000000-0000-4000-8000-000000000002","coreType":"IoActor","objectType":"coaty.IoActor"}}
        """
        let local = ProtocolLocalOperation.advertise(sourceID: staticRegistryID().uuid, payload: staticPayload(advertisement))
        #expect(runtime.send(local) == .accepted)
        runtime.drain { _ in }
        let sources = (0..<15).map { "11111111-1111-4111-8111-\(100_000_000_000 + $0)" }
        let routes = sources.map { String(repeating: "r", count: ProtocolBufferConfig.maxRouteBytes - $0.utf8.count) + $0 }
        for (source, route) in zip(sources, routes) {
            let peer = """
            {"object":{"objectId":"\(source)","coreType":"IoSource","objectType":"coaty.IoSource"}}
            """
            let association = """
            {"ioSourceId":"\(source)","ioActorId":"\(actor)","associatingRoute":"\(route)"}
            """
            #expect(receive("coaty/3/test/ADV:IoSource/\(owner)", peer, into: &runtime) == .accepted)
            runtime.drain { _ in }
            #expect(receive("coaty/3/test/ASC:ctx/\(owner)", association, into: &runtime) == .accepted)
            runtime.drain { _ in }
        }
        let prefix = "coaty/3/"
        let suffix = "/DAD/\(owner)"
        let namespace = String(repeating: "n", count: WireBufferConfig.maxTopicLength - prefix.utf8.count - suffix.utf8.count)
        let topic = prefix + namespace + suffix
        let withdrawal = "{\"objectIds\":[\"" + sources.joined(separator: "\",\"") + "\"]}"
        let payload = withdrawal + String(repeating: " ", count: 2048 - withdrawal.utf8.count)
        #expect(receive(topic, payload, into: &runtime) == .accepted)
        #expect(runtime.state.activeAssociations == 0)
        #expect(runtime.state.activeObjects == 1)
        let before = runtime.state
        #expect(receive(topic, payload, into: &runtime) == .rejected(.capacityExceeded))
        #expect(runtime.state == before)
        var actions: [OwnedProtocolAction] = []
        runtime.drain { actions.append($0.owned()) }
        guard actions.count == 31, case .deliver(let delivered) = actions[0] else {
            Issue.record("expected one delivery and 15 deactivation/removal pairs")
            return
        }
        #expect(delivered.payload == Array(payload.utf8))
        #expect(delivered.topic == Array(topic.utf8))
        for index in routes.indices {
            guard case .externalRouteDeactivated(let route) = actions[1 + 2 * index],
                  case .associationChanged(let release) = actions[2 + 2 * index] else {
                Issue.record("expected deactivation then removal for row \(index)")
                return
            }
            #expect(route.route == Array(routes[index].utf8))
            #expect(release.route == route.route)
            #expect(release.routeClassification == .external)
            #expect(release.delivery == delivered)
        }
    }

    private func receive<let capacity: Int>(
        _ route: String, _ payload: String, into runtime: inout StaticRuntime<capacity, 2048>
    ) -> ProtocolProcessOutcome {
        Array(route.utf8).withUnsafeBufferPointer { topic in
            Array(payload.utf8).withUnsafeBufferPointer { bytes in
                let frame = try! BorrowedProtocolFrame(
                    topic: TopicView(topicBytes: topic.baseAddress!, length: topic.count),
                    payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
                )
                return runtime.receive(frame, nowMS: 1, classifier: ReleaseRouteClassifier())
            }
        }
    }

    private func exerciseRelease<let capacity: Int>(_ runtime: consuming StaticRuntime<capacity, 2048>) {
        let owner = staticRegistryID().uuid
        let actor = "00000000-0000-4000-8000-000000000002"
        let advertisement = """
        {"object":{"objectId":"\(actor)","coreType":"IoActor","objectType":"coaty.IoActor","name":"actor"}}
        """
        let withdrawal = "{\"objectIds\":[\"\(actor)\"]}"
        let payload = withdrawal + String(repeating: " ", count: 2048 - withdrawal.utf8.count)
        let sources = (0..<capacity).map { "11111111-1111-4111-8111-\(100_000_000_000 + $0)" }
        let routes = sources.map { source in
            String(repeating: "r", count: ProtocolBufferConfig.maxRouteBytes - source.utf8.count) + source
        }
        // Refilling the entire table proves every slot is immediately reusable.
        for _ in 0..<2 {
            let advertised = Array(advertisement.utf8).withUnsafeBufferPointer { bytes in
                runtime.send(.advertise(sourceID: owner, payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)))
            }
            #expect(advertised == .accepted)
            runtime.drain { _ in }
            for index in 0..<capacity {
                let source = sources[index]
                let association = """
                {"ioSourceId":"\(source)","ioActorId":"\(actor)","associatingRoute":"\(routes[index])"}
                """
                let outcome = receive("coaty/3/test/ASC:ctx/\(source)", association, into: &runtime)
                guard outcome == .accepted else { Issue.record("row \(index) rejected: \(outcome)"); return }
                #expect(runtime.drain { _ in } == 2)
            }
            #expect(runtime.state.activeAssociations == capacity)
            let outcome = Array(payload.utf8).withUnsafeBufferPointer { bytes in
                let operation = ProtocolLocalOperation.deadvertise(
                    sourceID: owner, payload: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count)
                )
                return runtime.send(operation)
            }
            guard outcome == .accepted else { Issue.record("release rejected at \(capacity): \(outcome)"); return }
            #expect(runtime.state.activeObjects == 0)
            #expect(runtime.state.activeAssociations == 0)
            #expect(runtime.actionCount == 1 + 2 * capacity)
            var actions: [OwnedProtocolAction] = []
            runtime.drain { actions.append($0.owned()) }
            guard actions.count == 1 + 2 * capacity, case .publish(let published) = actions[0] else {
                Issue.record("expected withdrawal followed by two actions per row")
                return
            }
            #expect(published.payload == Array(payload.utf8))
            for index in 0..<capacity {
                guard case .externalRouteDeactivated(let route) = actions[1 + 2 * index],
                      case .associationChanged(let release) = actions[2 + 2 * index] else {
                    Issue.record("expected deactivation then removal for row \(index)")
                    return
                }
                #expect(route.sourceID == UUID16(parsing: sources[index]))
                #expect(route.actorID == UUID16(parsing: actor))
                #expect(route.route == Array(routes[index].utf8))
                #expect(release.sourceID == route.sourceID)
                #expect(release.actorID == route.actorID)
                #expect(release.route == route.route)
                #expect(release.routeClassification == .external)
                #expect(release.delivery.routeClassification == .coaty)
                #expect(release.change == .removed)
                #expect(release.delivery.payload == published.payload)
                #expect(release.delivery.routingKey == published.routingKey)
            }
        }
    }
}

extension StaticRuntimeTests {
    @Test("a visitor handling a local failure still drains both Advertise routes in order")
    func drainAfterVisitorFailure() throws {
        enum VisitError: Error { case rejected }
        func submit(_ index: Int) throws(VisitError) {
            if index == 0 { throw .rejected }
        }
        let advertisement: StaticString = """
        {"object":{"objectId":"00000000-0000-4000-8000-000000000002","coreType":"IoActor","objectType":"test.Actor"}}
        """
        let operation = ProtocolLocalOperation.advertise(sourceID: staticRegistryID().uuid, payload: staticPayload(advertisement))
        var tiny = try StaticRuntime<1, 512>(registryID: staticRegistryID())
        let before = tiny.state
        #expect(tiny.send(operation) == .rejected(.capacityExceeded))
        #expect(tiny.actionCount == 0)
        #expect(tiny.state == before)

        var runtime = try StaticRuntime<2, 512>(registryID: staticRegistryID())
        #expect(runtime.send(operation) == .accepted)
        #expect(runtime.actionCount == 2)
        var actions: [OwnedProtocolAction] = []
        var failures = 0
        let count = runtime.drain { action in
            actions.append(action.owned())
            do {
                try submit(actions.count - 1)
            } catch {
                failures += 1
                return
            }
        }
        #expect(failures == 1)
        #expect(count == 2)
        #expect(runtime.actionCount == 0)
        var control = try StaticRuntime<2, 512>(registryID: staticRegistryID())
        #expect(control.send(operation) == .accepted)
        var expected: [OwnedProtocolAction] = []
        control.drain { expected.append($0.owned()) }
        #expect(actions == expected)
        #expect(runtime.state == control.state)
        #expect(actions.compactMap { action -> Bool? in
            guard case .publish(let publication) = action else { return nil }
            return publication.isApplicationDelivery
        } == [true, false])
    }
}
