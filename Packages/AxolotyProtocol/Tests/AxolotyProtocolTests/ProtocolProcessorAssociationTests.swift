// Copyright (c) 2026 Atakan DULKER. Licensed under the MIT License.

import Testing
import AxolotyProtocol
import AxolotyWire

extension ProtocolProcessorTests {
    @Test("A larger topic budget cannot extend external route storage")
    func externalIoRouteStorageLimit() {
        var processor = ProtocolProcessor<1>()
        var sink = InlineProtocolActionSink<1>()
        let before = processor.state
        let route = Array(repeating: UInt8(ascii: "a"), count: ProtocolBufferConfig.maxRouteBytes + 1)
        let outcome = route.withUnsafeBufferPointer { bytes in
            processor.processInbound(
                .externalIo(
                    route: ByteSlice(bytes: bytes.baseAddress!, length: bytes.count),
                    payload: protocolSlice("true")
                ),
                nowMS: 1, maximumTopicLength: bytes.count, sink: &sink
            )
        }
        #expect(outcome == .rejected(.capacityExceeded))
        #expect(processor.state == before)
        #expect(sink.count == 0)
    }

    @Test("An Associate route is bounded by its decoded length", arguments: [WireProfile.coaty3JSON, .axoloty1CBOR])
    func associateRouteDecodedLengthLimit(profile: WireProfile) throws {
        let limit = ProtocolBufferConfig.maxRouteBytes
        let longest = String(repeating: "r", count: limit)
        #expect(try associate(route: longest, profile: profile) == .accepted)
        #expect(try associate(route: longest + "r", profile: profile) == .rejected(.capacityExceeded))
        guard profile == .coaty3JSON else { return }
        // Six encoded bytes decode to one, so this route fits.
        let escaped = "\\u0072" + String(repeating: "r", count: limit - 1)
        #expect(try associate(route: escaped, profile: profile) == .accepted)
        #expect(try associate(route: "\\q" + longest, profile: profile) == .rejected(.malformedPayload))
    }

    /// Sends one Associate with `route`, which is JSON string content for `coaty/3`.
    private func associate(route: String, profile: WireProfile) throws -> ProtocolProcessOutcome {
        let source = "00000000-0000-4000-8000-000000000001"
        let actor = "00000000-0000-4000-8000-000000000002"
        var payload = Array("{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"\(route)\"}".utf8)
        if profile == .axoloty1CBOR {
            var buffer = [UInt8](repeating: 0, count: WireBufferConfig.maxPayloadSize)
            let count = try buffer.withUnsafeMutableBufferPointer { output in
                var writer = WireCodec(profile: profile).writer(buffer: output.baseAddress!, capacity: output.count)
                try writer.beginObject()
                try writer.writeUUIDField("ioSourceId", UUID16(parsing: source)!)
                try writer.writeComma()
                try writer.writeUUIDField("ioActorId", UUID16(parsing: actor)!)
                try writer.writeComma()
                try withBorrowedBytes(route) { try writer.writeStringField("associatingRoute", $0) }
                try writer.endObject()
                return writer.position
            }
            payload = Array(buffer[..<count])
        }
        let prefix = profile == .coaty3JSON ? "coaty/3" : "axoloty/1"
        let topic = Array("\(prefix)/test/ASC:test-context/\(source)".utf8)
        var processor = ProtocolProcessor<4>(wireCodec: WireCodec(profile: profile))
        var sink = InlineProtocolActionSink<2>()
        return try topic.withUnsafeBufferPointer { topicBuffer in
            try payload.withUnsafeBufferPointer { payloadBuffer in
                let view = TopicView(topicBytes: topicBuffer.baseAddress!, length: topicBuffer.count)
                let bytes = ByteSlice(bytes: payloadBuffer.baseAddress!, length: payloadBuffer.count)
                return processor.processInbound(
                    .profile(try BorrowedProtocolFrame(topic: view, payload: bytes)), nowMS: 1, sink: &sink
                )
            }
        }
    }

    @Test("binding classifier accepts the exact external route and omits the flag")
    func externalRouteClassification() throws {
        let classifier = ExactProtocolRouteClassifier(
            externalRoute: "external/wire-compat-v1/io-external-1"
        )
        let route = Array("external/wire-compat-v1/io-external-1".utf8)
        let topic = Array("coaty/3/test/ASC:test-context/00000000-0000-0000-0000-000000000001".utf8)
        let payload = Array("{\"ioSourceId\":\"00000000-0000-0000-0000-000000000001\",\"ioActorId\":\"00000000-0000-0000-0000-000000000002\",\"associatingRoute\":\"external/wire-compat-v1/io-external-1\"}".utf8)
        var processor = ProtocolProcessor<1>()
        advertiseLocalEndpoint("00000000-0000-0000-0000-000000000001", coreType: "IoSource", into: &processor)
        var sink = InlineProtocolActionSink<1>()
        let result = try topic.withUnsafeBufferPointer { topicBuffer in
            try payload.withUnsafeBufferPointer { payloadBuffer in
                let view = TopicView(topicBytes: topicBuffer.baseAddress!, length: topicBuffer.count)
                let bytes = ByteSlice(bytes: payloadBuffer.baseAddress!, length: payloadBuffer.count)
                _ = route.withUnsafeBufferPointer { routeBuffer in
                    classifier.classify(ByteSlice(bytes: routeBuffer.baseAddress!, length: routeBuffer.count))
                }
                return processor.processInbound(
                    .profile(try BorrowedProtocolFrame(topic: view, payload: bytes)),
                    nowMS: 1,
                    classifier: classifier,
                    sink: &sink
                )
            }
        }
        #expect(result == .accepted)
        #expect(processor.state.activeAssociations == 1)
        #expect(sink.count == 1)
    }

    @Test("Associate routes are classified from decoded JSON string content")
    func escapedExternalRouteClassification() throws {
        let source = "00000000-0000-4000-8000-000000000001"
        let actor = "00000000-0000-4000-8000-000000000002"
        let classifier = ExactProtocolRouteClassifier(externalRoute: "external/wire-compat-v1/io-external-1")
        try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"external\\/wire-compat-v1\\/io-external-1\"}"
        ) { frame in
            var processor = ProtocolProcessor<1>()
            advertiseLocalEndpoint(source, coreType: "IoSource", into: &processor)
            var sink = InlineProtocolActionSink<1>()
            let result = processor.processInbound(.profile(frame), nowMS: 1, classifier: classifier, sink: &sink)
            #expect(result == .accepted)
            #expect(processor.state.activeAssociations == 1)
            guard case .associationChanged(let transition) = sink[0] else {
                Issue.record("escaped external route did not emit an association transition")
                return
            }
            #expect(transition.route?.owned() == Array("external/wire-compat-v1/io-external-1".utf8))
            #expect(transition.routeClassification == .external)
        }
    }

    @Test("profile and external IO on one source reach only the corresponding actor")
    func externalAssociationDeliveryClassification() throws {
        let source = "00000000-0000-4000-8000-000000000001"
        let actor = "00000000-0000-4000-8000-000000000002"
        let profileActor = "00000000-0000-4000-8000-000000000003"
        let route = "external/wire-compat-v1/io-external-1"
        let classifier = ExactProtocolRouteClassifier(externalRoute: "external/wire-compat-v1/io-external-1")
        var processor = ProtocolProcessor<2>()
        advertiseLocalEndpoint(actor, into: &processor)
        advertiseLocalEndpoint(profileActor, into: &processor)

        let establishedAction: OwnedProtocolAction = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"\(route)\"}"
        ) { frame in
            var sink = InlineProtocolActionSink<2>()
            let result = processor.processInbound(.profile(frame), nowMS: 1, classifier: classifier, sink: &sink)
            #expect(result == .accepted)
            return try #require(sink[0]).owned()
        }
        guard case .associationChanged(let transition) = establishedAction else {
            Issue.record("external Associate did not emit an association transition")
            return
        }
        #expect(transition.change == .established)
        #expect(transition.sourceID == UUID16(parsing: source)!)
        #expect(transition.actorID == UUID16(parsing: actor)!)
        #expect(transition.route == Array(route.utf8))
        #expect(transition.routeClassification == .external)
        #expect(transition.delivery.routeClassification == .external)

        let externalOnly = processor.state
        try withBorrowedFrame(topic: "coaty/3/test/IOV/\(source)", payload: "true") { frame in
            var sink = InlineProtocolActionSink<1>()
            #expect(processor.processInbound(.profile(frame), nowMS: 1, classifier: classifier, sink: &sink) == .ignored)
            #expect(sink.count == 0)
            #expect(processor.state == externalOnly)
        }

        try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: #"{"ioSourceId":"\#(source)","ioActorId":"\#(profileActor)","associatingRoute":"coaty/io"}"#
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            #expect(processor.processInbound(.profile(frame), nowMS: 2, classifier: classifier, sink: &sink) == .accepted)
        }
        // A single slot is sufficient only if preflight and fan-out both exclude the external actor.
        let delivered: OwnedProtocolAction = try withBorrowedFrame(
            topic: "coaty/3/test/IOV/\(source)",
            payload: "{\"value\":1}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            let result = processor.processInbound(.profile(frame), nowMS: 3, classifier: classifier, sink: &sink)
            #expect(result == .accepted)
            return try #require(sink[0]).owned()
        }
        guard case .deliver(let delivery) = delivered else {
            Issue.record("profile IoValue did not emit a delivery")
            return
        }
        #expect(delivery.routeClassification == .coaty)
        #expect(delivery.deliveryKey == .ioActor(UUID16(parsing: profileActor)!))

        var sink = InlineProtocolActionSink<1>()
        let input = BorrowedProtocolInput.externalIo(
            route: protocolSlice("external/wire-compat-v1/io-external-1"), payload: protocolSlice("true")
        )
        #expect(processor.processInbound(input, nowMS: 4, classifier: classifier, sink: &sink) == .accepted)
        guard case .deliver(let external) = try #require(sink[0]).owned() else {
            Issue.record("external IoValue did not emit a delivery")
            return
        }
        #expect(external.routeClassification == .external)
        #expect(external.deliveryKey == .ioActor(UUID16(parsing: actor)!))
    }

    @Test("foreign Associate events never consume the 16 local association slots")
    func foreignAssociationStorage() {
        do {
            let source = "00000000-0000-4000-8000-000000000001"
            let actor = "00000000-0000-4000-8000-000000000002"
            let topic = "coaty/3/test/ASC:test-context/\(source)"
            let classifier = MultiExternalRouteClassifier()
            var processor = ProtocolProcessor<16>()
            advertiseLocalEndpoint(actor, into: &processor)
            // A non-IO object and a peer advertisement do not confer local ownership.
            advertiseLocalEndpoint(source, coreType: "Identity", into: &processor)
            let peer = "00000000-0000-4000-8000-000000000100"
            try withBorrowedFrame(
                topic: "coaty/3/test/ADV:IoActor/\(peer)",
                payload: #"{"object":{"objectId":"\#(peer)","coreType":"IoActor","objectType":"coaty.IoActor"}}"#
            ) { frame in
                var sink = InlineProtocolActionSink<1>()
                #expect(processor.processInbound(.profile(frame), nowMS: 0, sink: &sink) == .accepted)
            }

            for number in 100...116 {
                let foreign = "00000000-0000-4000-8000-000000000\(number)"
                let payload = #"{"ioSourceId":"\#(source)","ioActorId":"\#(foreign)","associatingRoute":"external/io-a"}"#
                try withBorrowedFrame(topic: topic, payload: payload) { frame in
                    var sink = InlineProtocolActionSink<1>()
                    #expect(processor.processInbound(.profile(frame), nowMS: 1, classifier: classifier, sink: &sink) == .accepted)
                    guard case .deliver(let delivery) = sink[0] else {
                        Issue.record("Foreign Associate must emit just the original event")
                        return
                    }
                    #expect(delivery.routingKey.capability == .associate)
                    #expect(delivery.routeClassification == .external)
                    #expect(delivery.payload.ownedBytes() == Array(payload.utf8))
                }
            }
            #expect(processor.state.activeAssociations == 0)

            let detach = #"{"ioSourceId":"\#(source)","ioActorId":"\#(peer)"}"#
            try withBorrowedFrame(topic: topic, payload: detach) { frame in
                var sink = InlineProtocolActionSink<1>()
                #expect(processor.processInbound(.profile(frame), nowMS: 2, classifier: classifier, sink: &sink) == .accepted)
                guard case .deliver = sink[0] else {
                    Issue.record("Foreign detach must deliver without a local change")
                    return
                }
            }
            let local = #"{"ioSourceId":"\#(source)","ioActorId":"\#(actor)","associatingRoute":"coaty/io"}"#
            try withBorrowedFrame(topic: topic, payload: local) { frame in
                var sink = InlineProtocolActionSink<1>()
                #expect(processor.processInbound(.profile(frame), nowMS: 2, classifier: classifier, sink: &sink) == .accepted)
                guard case .associationChanged = sink[0] else {
                    Issue.record("Local actor did not receive an association transition")
                    return
                }
            }
            #expect(processor.state.activeAssociations == 1)
        } catch {
            Issue.record(error)
        }
    }

    @Test("external disassociation flags reject before state mutation")
    func externalDisassociationFlagRejects() throws {
        var processor = ProtocolProcessor<1>()
        var sink = InlineProtocolActionSink<1>()
        let result = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/00000000-0000-4000-8000-000000000001",
            payload: "{\"ioSourceId\":\"00000000-0000-4000-8000-000000000001\",\"ioActorId\":\"00000000-0000-4000-8000-000000000002\",\"isExternalRoute\":true}"
        ) { frame in
            processor.processInbound(
                .profile(frame),
                nowMS: 1,
                classifier: ExactProtocolRouteClassifier(externalRoute: "external/wire-compat-v1/io-external-1"),
                sink: &sink
            )
        }
        #expect(result == .rejected(.externalRouteMismatch))
        #expect(processor.state.activeAssociations == 0)
        #expect(sink.count == 0)
    }

    @Test("one actor retains multiple source routes until final detach")
    func multipleSourceAssociationLifetime() throws {
        let sourceOne = "00000000-0000-4000-8000-000000000001"
        let sourceTwo = "00000000-0000-4000-8000-000000000003"
        let actor = "00000000-0000-4000-8000-000000000002"
        var processor = ProtocolProcessor<4>()
        advertiseLocalEndpoint(actor, into: &processor)
        let classifier = ExactProtocolRouteClassifier(externalRoute: "external/wire-compat-v1/io-external-1")
        let first = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(sourceOne)",
            payload: "{\"ioSourceId\":\"\(sourceOne)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"coaty/source-one\"}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            return processor.processInbound(.profile(frame), nowMS: 1, classifier: classifier, sink: &sink)
        }
        #expect(first == .accepted)

        let second = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(sourceTwo)",
            payload: "{\"ioSourceId\":\"\(sourceTwo)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"coaty/source-two\"}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            return processor.processInbound(.profile(frame), nowMS: 2, classifier: classifier, sink: &sink)
        }
        #expect(second == .accepted)
        #expect(processor.state.activeAssociations == 2)

        let partialDetach = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(sourceOne)",
            payload: "{\"ioSourceId\":\"\(sourceOne)\",\"ioActorId\":\"\(actor)\"}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            return processor.processInbound(.profile(frame), nowMS: 3, classifier: classifier, sink: &sink)
        }
        #expect(partialDetach == .accepted)
        #expect(processor.state.activeAssociations == 1)

        let finalDetach = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(sourceTwo)",
            payload: "{\"ioSourceId\":\"\(sourceTwo)\",\"ioActorId\":\"\(actor)\"}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            return processor.processInbound(.profile(frame), nowMS: 4, classifier: classifier, sink: &sink)
        }
        #expect(finalDetach == .accepted)
        #expect(processor.state.activeAssociations == 0)
    }

    @Test("association removal snapshots the route before clearing state")
    func associationRemovalPreservesRoute() throws {
        let source = "00000000-0000-4000-8000-000000000001"
        let actor = "00000000-0000-4000-8000-000000000002"
        let route = "coaty/source-preserved"
        let classifier = ExactProtocolRouteClassifier(externalRoute: "external/unused")
        var processor = ProtocolProcessor<1>()
        advertiseLocalEndpoint(actor, into: &processor)
        var sink = InlineProtocolActionSink<1>()

        let established = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"\(route)\"}"
        ) { frame in
            processor.processInbound(.profile(frame), nowMS: 1, classifier: classifier, sink: &sink)
        }
        #expect(established == .accepted)
        sink.removeAll()

        let updatedRoute = "coaty/source-updated"
        let updatedAction: OwnedProtocolAction = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"\(updatedRoute)\"}"
        ) { frame in
            let result = processor.processInbound(.profile(frame), nowMS: 2, classifier: classifier, sink: &sink)
            #expect(result == .accepted)
            return try #require(sink[0]).owned()
        }
        guard case .associationChanged(let updatedTransition) = updatedAction else {
            Issue.record("Reassociation did not emit an association transition")
            return
        }
        #expect(updatedTransition.change == .updated)
        #expect(updatedTransition.sourceID == UUID16(parsing: source)!)
        #expect(updatedTransition.actorID == UUID16(parsing: actor)!)
        #expect(updatedTransition.route == Array(updatedRoute.utf8))
        #expect(updatedTransition.routeClassification == .coaty)
        #expect(updatedTransition.delivery.routingKey.capability == .associate)
        #expect(updatedTransition.delivery.routeClassification == .coaty)
        sink.removeAll()

        let removedAction: OwnedProtocolAction = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\"}"
        ) { frame in
            let result = processor.processInbound(.profile(frame), nowMS: 2, classifier: classifier, sink: &sink)
            #expect(result == .accepted)
            return try #require(sink[0]).owned()
        }
        guard case .associationChanged(let transition) = removedAction else {
            Issue.record("Disassociation did not emit an association transition")
            return
        }
        #expect(transition.change == .removed)
        #expect(transition.sourceID == UUID16(parsing: source))
        #expect(transition.actorID == UUID16(parsing: actor))
        #expect(transition.route == Array(updatedRoute.utf8))
        #expect(transition.routeClassification == .coaty)
    }

    @Test("unrelated associations are classified before a full sink")
    func unrelatedRouteDoesNotMaskCapacity() throws {
        var processor = ProtocolProcessor<1>()
        var sink = InlineProtocolActionSink<1>()
        let payloadText: StaticString = "{}"
        let payload = ByteSlice(bytes: payloadText.utf8Start, length: payloadText.utf8CodeUnitCount)
        let key = try ProtocolRoutingKey(capability: .channel, sourceID: Self.source)
        let appended = sink.append(.deliver(BorrowedProtocolDelivery(routingKey: key, payload: payload)))
        #expect(appended)

        let result = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/00000000-0000-4000-8000-000000000001",
            payload: "{\"ioSourceId\":\"00000000-0000-4000-8000-000000000001\",\"ioActorId\":\"00000000-0000-4000-8000-000000000002\",\"associatingRoute\":\"unrelated\"}"
        ) { frame in
            processor.processInbound(.profile(frame), nowMS: 1, classifier: UnrelatedRouteClassifier(), sink: &sink)
        }
        #expect(result == .ignored)
        #expect(sink.count == 1)
        #expect(processor.state.activeAssociations == 0)
    }

    @Test("IoValue accepts both bare JSON and arbitrary borrowed bytes")
    func ioValuePayloadModes() throws {
        let topic = Array("coaty/3/test/IOV/00000000-0000-4000-8000-000000000001".utf8)
        let binary: [UInt8] = [0x00, 0xA5, 0xFF]
        var processor = ProtocolProcessor<2>()
        let actor = "00000000-0000-4000-8000-000000000002"
        advertiseLocalEndpoint(actor, into: &processor)
        try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/00000000-0000-4000-8000-000000000001",
            payload: #"{"ioSourceId":"00000000-0000-4000-8000-000000000001","ioActorId":"\#(actor)","associatingRoute":"coaty/io"}"#
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            #expect(processor.processInbound(.profile(frame), nowMS: 0, sink: &sink) == .accepted)
        }
        let binaryResult = try topic.withUnsafeBufferPointer { topicBuffer in
            try binary.withUnsafeBufferPointer { payloadBuffer in
                let view = TopicView(topicBytes: topicBuffer.baseAddress!, length: topicBuffer.count)
                let payload = ByteSlice(bytes: payloadBuffer.baseAddress!, length: payloadBuffer.count)
                var sink = InlineProtocolActionSink<1>()
                return processor.processInbound(.profile(try BorrowedProtocolFrame(topic: view, payload: payload)), nowMS: 1, sink: &sink)
            }
        }
        #expect(binaryResult == .accepted)

        let json = Array("42".utf8)
        let jsonResult = try topic.withUnsafeBufferPointer { topicBuffer in
            try json.withUnsafeBufferPointer { payloadBuffer in
                let view = TopicView(topicBytes: topicBuffer.baseAddress!, length: topicBuffer.count)
                let payload = ByteSlice(bytes: payloadBuffer.baseAddress!, length: payloadBuffer.count)
                var sink = InlineProtocolActionSink<1>()
                return processor.processInbound(.profile(try BorrowedProtocolFrame(topic: view, payload: payload)), nowMS: 2, sink: &sink)
            }
        }
        #expect(jsonResult == .accepted)
    }

    @Test("coaty/3 IoValue admits non-JSON bytes starting with all 17 JSON-start bytes and rejects empty payloads")
    func coaty3RawIoValueStartBytesAndEmpty() throws {
        let source = "00000000-0000-4000-8000-000000000001"
        let actor = "00000000-0000-4000-8000-000000000002"
        let externalRoute = "external/io-a"
        let classifier = MultiExternalRouteClassifier()
        var processor = ProtocolProcessor<4>(wireCodec: WireCodec(profile: .coaty3JSON))

        try withBorrowedFrame(
            topic: "coaty/3/test/ADV:CoatyObject/\(actor)",
            payload: "{\"object\":{\"objectId\":\"\(actor)\",\"coreType\":\"IoActor\",\"objectType\":\"coaty.IoActor\",\"name\":\"actor\"}}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            let operation = try ProtocolLocalOperation(capability: .advertise, sourceID: UUID16(parsing: actor)!, payload: frame.payload)
            #expect(processor.processOutbound(operation, sink: &sink) == .accepted)
        }
        try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"\(externalRoute)\"}"
        ) { frame in
            var sink = InlineProtocolActionSink<2>()
            #expect(processor.processInbound(.profile(frame), nowMS: 1, classifier: classifier, sink: &sink) == .accepted)
        }

        let profileActor = "00000000-0000-4000-8000-000000000003"
        advertiseLocalEndpoint(profileActor, into: &processor)
        try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: #"{"ioSourceId":"\#(source)","ioActorId":"\#(profileActor)","associatingRoute":"coaty/io"}"#
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            #expect(processor.processInbound(.profile(frame), nowMS: 2, classifier: classifier, sink: &sink) == .accepted)
        }

        let jsonStartPayloads: [[UInt8]] = [
            [0x22, 0x61, 0x62, 0x63],             // "abc
            [0x2D, 0x00, 0x01, 0x02],             // - + binary
        ] + (UInt8(0x30)...UInt8(0x39)).map { digit in
            [digit, 0x33, 0x2E, 0x35, 0x20, 0x43] // 03.5 C .. 93.5 C
        } + [
            [0x5B, 0x00, 0x01],                   // [ + binary
            [0x66, 0x61, 0x6C, 0x73],             // fals
            [0x6E, 0x75, 0x6C, 0x21],             // nul!
            [0x74, 0x72, 0x75, 0x21],             // tru!
            [0x7B, 0x00, 0x00, 0x00],             // 4-byte LE starting with '{'
        ]
        #expect(jsonStartPayloads.count == 17)

        let profileTopic = Array("coaty/3/test/IOV/\(source)".utf8)
        let externalBytes = Array(externalRoute.utf8)
        var nowMS: UInt32 = 10
        for raw in jsonStartPayloads {
            raw.withUnsafeBufferPointer { rawBuffer in
                let slice = ByteSlice(bytes: rawBuffer.baseAddress!, length: rawBuffer.count)
                #expect(!WireReader.isValidJSONValue(slice))
            }

            let profileAction = try profileTopic.withUnsafeBufferPointer { topicBuffer in
                try raw.withUnsafeBufferPointer { payloadBuffer in
                    let view = TopicView(topicBytes: topicBuffer.baseAddress!, length: topicBuffer.count)
                    let payload = ByteSlice(bytes: payloadBuffer.baseAddress!, length: payloadBuffer.count)
                    var sink = InlineProtocolActionSink<2>()
                    let outcome = processor.processInbound(
                        .profile(try BorrowedProtocolFrame(topic: view, payload: payload)),
                        nowMS: nowMS,
                        classifier: classifier,
                        sink: &sink
                    )
                    #expect(outcome == .accepted)
                    return sink[0]?.owned()
                }
            }
            guard case .deliver(let profileDelivery) = profileAction else {
                Issue.record("profile raw IoValue did not deliver for leading byte \(raw[0])")
                return
            }
            #expect(profileDelivery.payload == raw)

            let externalAction = externalBytes.withUnsafeBufferPointer { routeBuffer in
                raw.withUnsafeBufferPointer { payloadBuffer in
                    let routeSlice = ByteSlice(bytes: routeBuffer.baseAddress!, length: routeBuffer.count)
                    let payloadSlice = ByteSlice(bytes: payloadBuffer.baseAddress!, length: payloadBuffer.count)
                    var sink = InlineProtocolActionSink<2>()
                    let outcome = processor.processInbound(
                        .externalIo(route: routeSlice, payload: payloadSlice),
                        nowMS: nowMS &+ 1,
                        classifier: classifier,
                        sink: &sink
                    )
                    #expect(outcome == .accepted)
                    return sink[0]?.owned()
                }
            }
            guard case .deliver(let externalDelivery) = externalAction else {
                Issue.record("external raw IoValue did not deliver for leading byte \(raw[0])")
                return
            }
            #expect(externalDelivery.routeClassification == .external)
            #expect(externalDelivery.payload == raw)
            nowMS &+= 2
        }

        // Zero-length payloads reject consistently across profile and external routes on both profiles.
        for profile in [WireProfile.coaty3JSON, .axoloty1CBOR] {
            var emptyProcessor = ProtocolProcessor<4>(wireCodec: WireCodec(profile: profile))
            let prefix = profile == .coaty3JSON ? "coaty/3" : "axoloty/1"
            let emptyTopic = Array("\(prefix)/test/IOV/\(source)".utf8)
            try emptyTopic.withUnsafeBufferPointer { topicBuffer in
                let view = TopicView(topicBytes: topicBuffer.baseAddress!, length: topicBuffer.count)
                var sink = InlineProtocolActionSink<1>()
                let outcome = emptyProcessor.processInbound(
                    .profile(try BorrowedProtocolFrame(topic: view, payload: .empty)),
                    nowMS: 1,
                    classifier: classifier,
                    sink: &sink
                )
                #expect(outcome == .rejected(.malformedPayload))
                #expect(sink.count == 0)
            }
            externalBytes.withUnsafeBufferPointer { routeBuffer in
                let routeSlice = ByteSlice(bytes: routeBuffer.baseAddress!, length: routeBuffer.count)
                var sink = InlineProtocolActionSink<1>()
                let outcome = emptyProcessor.processInbound(
                    .externalIo(route: routeSlice, payload: .empty),
                    nowMS: 2,
                    classifier: classifier,
                    sink: &sink
                )
                #expect(outcome == .rejected(.malformedPayload))
                #expect(sink.count == 0)
            }
        }
    }

    @Test("association lifecycle effects preserve ordered route replacement")
    func associationLifecycleOrdering() throws {
        let source = "00000000-0000-4000-8000-000000000001"
        let actor = "00000000-0000-4000-8000-000000000002"
        let firstRoute = "external/io-a"
        let secondRoute = "external/io-b"
        let classifier = MultiExternalRouteClassifier()
        var processor = ProtocolProcessor<4>()

        try withBorrowedFrame(
            topic: "coaty/3/test/ADV:CoatyObject/\(actor)",
            payload: "{\"object\":{\"objectId\":\"\(actor)\",\"coreType\":\"IoActor\",\"objectType\":\"coaty.IoActor\",\"name\":\"actor\"}}"
        ) { frame in
            var sink = InlineProtocolActionSink<2>()
            let operation = try ProtocolLocalOperation(capability: .advertise, sourceID: UUID16(parsing: actor)!, payload: frame.payload)
            #expect(processor.processOutbound(operation, sink: &sink) == .accepted)
        }

        let established = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"\(firstRoute)\",\"updateRate\":500}"
        ) { frame in
            var sink = InlineProtocolActionSink<2>()
            let result = processor.processInbound(.profile(frame), nowMS: 1, classifier: classifier, sink: &sink)
            #expect(result == .accepted)
            return (result, sink[0], sink[1])
        }
        #expect(established.0 == .accepted)
        guard case .associationChanged = established.1,
              case .externalRouteActivated = established.2 else {
            Issue.record("external establishment did not emit association then activation")
            return
        }

        let replaced = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"\(secondRoute)\",\"updateRate\":750}"
        ) { frame in
            var sink = InlineProtocolActionSink<3>()
            let result = processor.processInbound(.profile(frame), nowMS: 2, classifier: classifier, sink: &sink)
            #expect(result == .accepted)
            return (sink[0], sink[1], sink[2])
        }
        guard case .externalRouteDeactivated = replaced.0,
              case .associationChanged = replaced.1,
              case .externalRouteActivated = replaced.2 else {
            Issue.record("external replacement effect order changed")
            return
        }

        let removed = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\"}"
        ) { frame in
            var sink = InlineProtocolActionSink<2>()
            let result = processor.processInbound(.profile(frame), nowMS: 3, classifier: classifier, sink: &sink)
            #expect(result == .accepted)
            return (sink[0], sink[1])
        }
        guard case .externalRouteDeactivated = removed.0,
              case .associationChanged(let transition) = removed.1 else {
            Issue.record("external removal effect order changed")
            return
        }
        #expect(transition.change == .removed)
        #expect(processor.ioAssociationState(forActor: UUID16(parsing: actor)!).hasAssociations == false)
    }

    @Test("duplicate associations are idempotent and rates aggregate by endpoint")
    func associationDuplicateAndStateAggregation() throws {
        let source = "00000000-0000-4000-8000-000000000001"
        let sourceTwo = "00000000-0000-4000-8000-000000000003"
        let actor = "00000000-0000-4000-8000-000000000002"
        var processor = ProtocolProcessor<4>()
        advertiseLocalEndpoint(actor, into: &processor)
        let classifier = MultiExternalRouteClassifier()
        let payload = "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"coaty/io-a\",\"updateRate\":500}"
        var sink = InlineProtocolActionSink<2>()
        let first = try withBorrowedFrame(topic: "coaty/3/test/ASC:test-context/\(source)", payload: payload) { frame in
            processor.processInbound(.profile(frame), nowMS: 1, classifier: classifier, sink: &sink)
        }
        #expect(first == .accepted)
        let generation = processor.state.generation
        sink.removeAll()
        let duplicate = try withBorrowedFrame(topic: "coaty/3/test/ASC:test-context/\(source)", payload: payload) { frame in
            processor.processInbound(.profile(frame), nowMS: 2, classifier: classifier, sink: &sink)
        }
        #expect(duplicate == .ignored)
        #expect(sink.count == 0)
        #expect(processor.state.generation == generation)

        let secondPayload = "{\"ioSourceId\":\"\(sourceTwo)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"coaty/io-b\",\"updateRate\":800}"
        let second = try withBorrowedFrame(topic: "coaty/3/test/ASC:test-context/\(sourceTwo)", payload: secondPayload) { frame in
            processor.processInbound(.profile(frame), nowMS: 3, classifier: classifier, sink: &sink)
        }
        #expect(second == .accepted)
        let actorState = processor.ioAssociationState(forActor: UUID16(parsing: actor)!)
        #expect(actorState.associationCount == 2)
        #expect(actorState.recommendedUpdateRateMS == 800)
        #expect(processor.ioAssociationState(forSource: UUID16(parsing: source)!).recommendedUpdateRateMS == 500)
    }

    @Test("association rates and external flags validate without mutation")
    func associationRateValidationAndFlagConsistency() throws {
        let source = "00000000-0000-4000-8000-000000000001"
        let actor = "00000000-0000-4000-8000-000000000002"
        var processor = ProtocolProcessor<2>()
        advertiseLocalEndpoint(source, coreType: "IoSource", into: &processor)
        let classifier = MultiExternalRouteClassifier()

        let zeroRate = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"coaty/zero\",\"isExternalRoute\":false,\"updateRate\":0}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            return processor.processInbound(.profile(frame), nowMS: 1, classifier: classifier, sink: &sink)
        }
        #expect(zeroRate == .accepted)
        #expect(processor.ioAssociationState(forSource: UUID16(parsing: source)!).recommendedUpdateRateMS == 0)

        let omittedFlag = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"coaty/zero\",\"updateRate\":1}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            return processor.processInbound(.profile(frame), nowMS: 2, classifier: classifier, sink: &sink)
        }
        #expect(omittedFlag == .accepted)

        let noRate = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"coaty/zero\"}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            return processor.processInbound(.profile(frame), nowMS: 3, classifier: classifier, sink: &sink)
        }
        #expect(noRate == .accepted)
        #expect(processor.ioAssociationState(forSource: UUID16(parsing: source)!).recommendedUpdateRateMS == nil)

        let beforeInvalid = processor.state
        let negative = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"coaty/negative\",\"updateRate\":-1}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            return processor.processInbound(.profile(frame), nowMS: 4, classifier: classifier, sink: &sink)
        }
        #expect(negative == .rejected(.malformedPayload))
        #expect(processor.state == beforeInvalid)

        let overflow = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"coaty/overflow\",\"updateRate\":4294967296}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            return processor.processInbound(.profile(frame), nowMS: 5, classifier: classifier, sink: &sink)
        }
        #expect(overflow == .rejected(.malformedPayload))
        #expect(processor.state == beforeInvalid)

        let contradictoryCoaty = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"coaty/contradictory\",\"isExternalRoute\":true}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            return processor.processInbound(.profile(frame), nowMS: 6, classifier: classifier, sink: &sink)
        }
        #expect(contradictoryCoaty == .rejected(.externalRouteMismatch))
        #expect(processor.state == beforeInvalid)

        let contradictoryExternal = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"external/io-a\",\"isExternalRoute\":false}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            return processor.processInbound(.profile(frame), nowMS: 7, classifier: classifier, sink: &sink)
        }
        #expect(contradictoryExternal == .rejected(.externalRouteMismatch))
        #expect(processor.state == beforeInvalid)

        let maxRate = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"external/io-a\",\"isExternalRoute\":true,\"updateRate\":4294967295}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            return processor.processInbound(.profile(frame), nowMS: 8, classifier: classifier, sink: &sink)
        }
        #expect(maxRate == .accepted)
        #expect(processor.ioAssociationState(forSource: UUID16(parsing: source)!).recommendedUpdateRateMS == UInt32.max)
    }

    @Test("outbound IoValue deduplicates exact association routes")
    func outboundIoValueRouteDeduplication() throws {
        let source = "00000000-0000-4000-8000-000000000001"
        let actorOne = "00000000-0000-4000-8000-000000000002"
        let actorTwo = "00000000-0000-4000-8000-000000000003"
        var processor = ProtocolProcessor<4>()
        advertiseLocalEndpoint(source, coreType: "IoSource", into: &processor)
        let classifier = MultiExternalRouteClassifier()
        for (actor, route) in [(actorOne, "coaty/shared"), (actorTwo, "coaty/shared"), ("00000000-0000-4000-8000-000000000004", "coaty/distinct")] {
            let payload = "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"\(route)\"}"
            try withBorrowedFrame(topic: "coaty/3/test/ASC:test-context/\(source)", payload: payload) { frame in
                var sink = InlineProtocolActionSink<1>()
                #expect(processor.processInbound(.profile(frame), nowMS: 1, classifier: classifier, sink: &sink) == .accepted)
            }
        }
        let value = Array("{\"value\":1}".utf8)
        try value.withUnsafeBufferPointer { buffer in
            let operation = try ProtocolLocalOperation(
                capability: .ioValue,
                sourceID: UUID16(parsing: source)!,
                payload: ByteSlice(bytes: buffer.baseAddress!, length: buffer.count)
            )
            var sink = InlineProtocolActionSink<2>()
            #expect(processor.processOutbound(operation, sink: &sink) == .accepted)
            guard case .publish(let first) = try #require(sink[0]).owned(),
                  case .associationRoute(let firstRoute, _) = first.target,
                  case .publish(let second) = try #require(sink[1]).owned(),
                  case .associationRoute(let secondRoute, _) = second.target else {
                Issue.record("IoValue did not publish association routes")
                return
            }
            #expect(firstRoute == Array("coaty/shared".utf8))
            #expect(secondRoute == Array("coaty/distinct".utf8))
            #expect(first.isApplicationDelivery)
            #expect(!second.isApplicationDelivery)
        }
    }

    @Test("external ingress reaches only active local actors")
    func externalIngressTargetsLocalActors() throws {
        let source = "00000000-0000-4000-8000-000000000001"
        let actor = "00000000-0000-4000-8000-000000000002"
        let route = "external/io-a"
        var processor = ProtocolProcessor<2>()
        let classifier = MultiExternalRouteClassifier()
        try withBorrowedFrame(
            topic: "coaty/3/test/ADV:CoatyObject/\(actor)",
            payload: "{\"object\":{\"objectId\":\"\(actor)\",\"coreType\":\"IoActor\",\"objectType\":\"coaty.IoActor\",\"name\":\"actor\"}}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            let operation = try ProtocolLocalOperation(capability: .advertise, sourceID: UUID16(parsing: actor)!, payload: frame.payload)
            #expect(processor.processOutbound(operation, sink: &sink) == .accepted)
        }
        try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"\(route)\"}"
        ) { frame in
            var sink = InlineProtocolActionSink<2>()
            #expect(processor.processInbound(.profile(frame), nowMS: 1, classifier: classifier, sink: &sink) == .accepted)
        }
        try withBorrowedBytes(route) { routeBytes in
            try withBorrowedBytes("{\"value\":1}") { valueBytes in
                var sink = InlineProtocolActionSink<1>()
                #expect(processor.processInbound(.externalIo(route: routeBytes, payload: valueBytes), nowMS: 2, classifier: classifier, sink: &sink) == .accepted)
                guard case .deliver(let delivery) = try #require(sink[0]).owned() else {
                    Issue.record("external IO did not deliver")
                    return
                }
                #expect(delivery.deliveryKey == .ioActor(UUID16(parsing: actor)!))
                #expect(delivery.routeClassification == .external)
            }
        }
        try withBorrowedBytes("external/late") { lateRoute in
            try withBorrowedBytes("{}") { valueBytes in
                var sink = InlineProtocolActionSink<1>()
                #expect(processor.processInbound(.externalIo(route: lateRoute, payload: valueBytes), nowMS: 3, classifier: classifier, sink: &sink) == .ignored)
                #expect(sink.count == 0)
            }
        }
    }

    @Test("external ingress fans out to local actors and rejects saturation atomically")
    func externalIngressFanoutAndSaturation() throws {
        let source = "00000000-0000-4000-8000-000000000001"
        let actorOne = "00000000-0000-4000-8000-000000000002"
        let actorTwo = "00000000-0000-4000-8000-000000000003"
        let remoteActor = "00000000-0000-4000-8000-000000000004"
        let route = "external/io-a"
        var processor = ProtocolProcessor<4>()
        let classifier = MultiExternalRouteClassifier()

        for actor in [actorOne, actorTwo] {
            try withBorrowedFrame(
                topic: "coaty/3/test/ADV:CoatyObject/\(actor)",
                payload: "{\"object\":{\"objectId\":\"\(actor)\",\"coreType\":\"IoActor\",\"objectType\":\"coaty.IoActor\",\"name\":\"actor\"}}"
            ) { frame in
                var sink = InlineProtocolActionSink<1>()
                let operation = try ProtocolLocalOperation(
                    capability: .advertise,
                    sourceID: UUID16(parsing: actor)!,
                    payload: frame.payload
                )
                #expect(processor.processOutbound(operation, sink: &sink) == .accepted)
            }
        }

        for actor in [actorOne, actorTwo, remoteActor] {
            try withBorrowedFrame(
                topic: "coaty/3/test/ASC:test-context/\(source)",
                payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"\(route)\"}"
            ) { frame in
                var sink = InlineProtocolActionSink<2>()
                let result = processor.processInbound(.profile(frame), nowMS: 1, classifier: classifier, sink: &sink)
                #expect(result == .accepted)
            }
        }

        let beforeSaturation = processor.state
        try withBorrowedBytes(route) { routeBytes in
            try withBorrowedBytes("{\"value\":1}") { valueBytes in
                var sink = InlineProtocolActionSink<1>()
                let result = processor.processInbound(
                    .externalIo(route: routeBytes, payload: valueBytes),
                    nowMS: 2,
                    classifier: classifier,
                    sink: &sink
                )
                #expect(result == .rejected(.capacityExceeded))
                #expect(sink.count == 0)
                #expect(processor.state == beforeSaturation)
            }
        }

        try withBorrowedBytes(route) { routeBytes in
            try withBorrowedBytes("{\"value\":1}") { valueBytes in
                var sink = InlineProtocolActionSink<2>()
                let result = processor.processInbound(
                    .externalIo(route: routeBytes, payload: valueBytes),
                    nowMS: 3,
                    classifier: classifier,
                    sink: &sink
                )
                #expect(result == .accepted)
                #expect(sink.count == 2)
                guard case .deliver(let first) = try #require(sink[0]).owned(),
                      case .deliver(let second) = try #require(sink[1]).owned() else {
                    Issue.record("external fanout did not emit deliveries")
                    return
                }
                #expect(first.deliveryKey == .ioActor(UUID16(parsing: actorOne)!))
                #expect(second.deliveryKey == .ioActor(UUID16(parsing: actorTwo)!))
            }
        }

        for actor in [actorOne, actorTwo] {
            try withBorrowedFrame(
                topic: "coaty/3/test/ASC:test-context/\(source)",
                payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\"}"
            ) { frame in
                var sink = InlineProtocolActionSink<2>()
                #expect(processor.processInbound(.profile(frame), nowMS: 4, classifier: classifier, sink: &sink) == .accepted)
            }
        }
        try withBorrowedBytes(route) { routeBytes in
            try withBorrowedBytes("{\"value\":2}") { valueBytes in
                var sink = InlineProtocolActionSink<1>()
                #expect(processor.processInbound(.externalIo(route: routeBytes, payload: valueBytes), nowMS: 5, classifier: classifier, sink: &sink) == .ignored)
                #expect(sink.count == 0)
            }
        }
        try withBorrowedBytes("external/io-b") { lateRoute in
            try withBorrowedBytes("{\"value\":3}") { valueBytes in
                var sink = InlineProtocolActionSink<1>()
                #expect(processor.processInbound(.externalIo(route: lateRoute, payload: valueBytes), nowMS: 6, classifier: classifier, sink: &sink) == .ignored)
                #expect(sink.count == 0)
            }
        }
    }

    @Test("multi-effect rejection leaves association state and sink unchanged")
    func associationEffectCapacityIsAtomic() throws {
        let source = "00000000-0000-4000-8000-000000000001"
        let actor = "00000000-0000-4000-8000-000000000002"
        var processor = ProtocolProcessor<2>()
        let classifier = MultiExternalRouteClassifier()
        try withBorrowedFrame(
            topic: "coaty/3/test/ADV:CoatyObject/\(actor)",
            payload: "{\"object\":{\"objectId\":\"\(actor)\",\"coreType\":\"IoActor\",\"objectType\":\"coaty.IoActor\",\"name\":\"actor\"}}"
        ) { frame in
            var sink = InlineProtocolActionSink<1>()
            let operation = try ProtocolLocalOperation(capability: .advertise, sourceID: UUID16(parsing: actor)!, payload: frame.payload)
            #expect(processor.processOutbound(operation, sink: &sink) == .accepted)
        }
        try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"external/io-a\"}"
        ) { frame in
            var sink = InlineProtocolActionSink<2>()
            #expect(processor.processInbound(.profile(frame), nowMS: 1, classifier: classifier, sink: &sink) == .accepted)
        }
        let before = processor.state
        var sink = InlineProtocolActionSink<3>()
        let key = try ProtocolRoutingKey(capability: .channel, sourceID: Self.source)
        let marker = ByteSlice(bytes: StaticString("{}").utf8Start, length: 2)
        let markerAppended = sink.append(.deliver(BorrowedProtocolDelivery(routingKey: key, payload: marker)))
        #expect(markerAppended)
        let result = try withBorrowedFrame(
            topic: "coaty/3/test/ASC:test-context/\(source)",
            payload: "{\"ioSourceId\":\"\(source)\",\"ioActorId\":\"\(actor)\",\"associatingRoute\":\"external/io-b\"}"
        ) { frame in
            processor.processInbound(.profile(frame), nowMS: 2, classifier: classifier, sink: &sink)
        }
        #expect(result == .rejected(.capacityExceeded))
        #expect(sink.count == 1)
        #expect(processor.state == before)
    }
}
